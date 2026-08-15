import { ErrorEvent, MessageEvents, ThreadWorkerGlobalScope, worker } from '@kit.ArkTS';
import {
  OfflineRecognizer,
  OfflineRecognizerConfig,
  OfflineStream,
  OnlineRecognizerResult,
  OfflineSpeakerDiarization,
  OfflineSpeakerDiarizationConfig,
  OfflineSpeakerDiarizationSegment,
  readWaveFromBinary,
  SileroVadConfig,
  TenVadConfig,
  SpeechSegment,
  Vad,
  VadConfig
} from 'sherpa_onnx';
import { Context } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';

const workerPort: ThreadWorkerGlobalScope = worker.workerPort;

class TimedText {
  start: number;
  end: number;
  text: string;

  constructor(start: number, end: number, text: string) {
    this.start = start;
    this.end = end;
    this.text = text;
  }
}

class WaveData {
  samples: Float32Array = new Float32Array();
  sampleRate: number = 0;
}

let recognizer: OfflineRecognizer;
let vad: Vad;
let diarizer: OfflineSpeakerDiarization;

function initVad(context: Context): Vad {
  const config = new VadConfig(
    new SileroVadConfig('silero_vad.onnx', 0.5, 0.25, 0.5, 512),
    new TenVadConfig('', 0.5, 0.25, 0.5, 256),
    16000,
    true,
    1
  );
  return new Vad(config, 120, context.resourceManager);
}

function initRecognizer(context: Context): OfflineRecognizer {
  const config = new OfflineRecognizerConfig();
  const modelDir = 'sherpa-onnx-small-zipformer-ru-2024-09-18';
  config.modelConfig.transducer.encoder = `${modelDir}/encoder.int8.onnx`;
  config.modelConfig.transducer.decoder = `${modelDir}/decoder.onnx`;
  config.modelConfig.transducer.joiner = `${modelDir}/joiner.int8.onnx`;
  config.modelConfig.tokens = `${modelDir}/tokens.txt`;
  config.modelConfig.modelType = 'transducer';
  config.modelConfig.numThreads = 2;
  config.modelConfig.debug = false;
  config.ruleFsts = '';
  return new OfflineRecognizer(config, context.resourceManager);
}

function initDiarizer(context: Context): OfflineSpeakerDiarization {
  const config = new OfflineSpeakerDiarizationConfig();
  config.segmentation.pyannote.model = 'sherpa-onnx-pyannote-segmentation-3-0/model.int8.onnx';
  config.segmentation.pyannote.windowShiftRatio = 0.1;
  config.segmentation.numThreads = 2;
  config.segmentation.debug = false;
  config.embedding.model = '3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx';
  config.embedding.numThreads = 2;
  config.embedding.debug = false;
  config.clustering.numClusters = -1;
  config.clustering.threshold = 0.5;
  config.minDurationOn = 0.2;
  config.minDurationOff = 0.5;
  return new OfflineSpeakerDiarization(config, context.resourceManager);
}

function readWave(filename: string): WaveData {
  const fp = fileIo.openSync(filename, fileIo.OpenMode.READ_ONLY);
  const stat = fileIo.statSync(fp.fd);
  const buffer = new ArrayBuffer(stat.size);
  fileIo.readSync(fp.fd, buffer);
  fileIo.closeSync(fp);
  const wave = readWaveFromBinary(new Uint8Array(buffer));
  const result = new WaveData();
  result.samples = wave.samples;
  result.sampleRate = wave.sampleRate;
  return result;
}

function recognize(wave: WaveData): TimedText[] {
  vad.reset();
  const result: TimedText[] = [];
  const windowSize = vad.config.sileroVad.windowSize;
  for (let i = 0; i < wave.samples.length; i += windowSize) {
    vad.acceptWaveform(wave.samples.subarray(i, Math.min(i + windowSize, wave.samples.length)));
    if (i + windowSize >= wave.samples.length) {
      vad.flush();
    }
    while (!vad.isEmpty()) {
      const speech: SpeechSegment = vad.front();
      const start = speech.start / wave.sampleRate;
      const end = start + speech.samples.length / wave.sampleRate;
      if (end - start >= 0.2) {
        const stream: OfflineStream = recognizer.createStream();
        stream.acceptWaveform({ samples: speech.samples, sampleRate: wave.sampleRate });
        recognizer.decode(stream);
        const decoded: OnlineRecognizerResult = recognizer.getResult(stream);
        const clean = decoded.text.trim();
        if (clean.length > 0) {
          result.push(new TimedText(start, end, clean));
        }
      }
      const progress = 8 + Math.min(70, (speech.start + speech.samples.length) / wave.samples.length * 70);
      workerPort.postMessage({ msgType: 'progress', progress, stage: 'Распознаём речь' });
      vad.pop();
    }
  }
  return result;
}

function formatTime(seconds: number): string {
  const total = Math.max(0, Math.floor(seconds));
  const hours = Math.floor(total / 3600);
  const minutes = Math.floor((total % 3600) / 60);
  const secs = total % 60;
  const h = hours.toString().padStart(2, '0');
  const m = minutes.toString().padStart(2, '0');
  const s = secs.toString().padStart(2, '0');
  return hours > 0 ? `${h}:${m}:${s}` : `${m}:${s}`;
}

function speakerFor(part: TimedText, speakers: OfflineSpeakerDiarizationSegment[]): number {
  let bestSpeaker = -1;
  let bestOverlap = 0;
  for (let i = 0; i < speakers.length; i++) {
    const item = speakers[i];
    const overlap = Math.max(0, Math.min(part.end, item.end) - Math.max(part.start, item.start));
    if (overlap > bestOverlap) {
      bestOverlap = overlap;
      bestSpeaker = item.speaker;
    }
  }
  return bestSpeaker;
}

function readable(parts: TimedText[], speakers: OfflineSpeakerDiarizationSegment[]): string {
  const blocks: string[] = [];
  for (let i = 0; i < parts.length; i++) {
    const part = parts[i];
    const speaker = speakerFor(part, speakers);
    const label = speaker >= 0 ? `Спикер ${speaker + 1}` : 'Речь';
    blocks.push(`${label} · ${formatTime(part.start)}\n${part.text}`);
  }
  return blocks.join('\n\n');
}

async function transcribe(filename: string): Promise<void> {
  try {
    const wave = readWave(filename);
    if (wave.sampleRate !== 16000) {
      throw new Error('Не удалось подготовить звук с частотой 16 кГц');
    }
    workerPort.postMessage({ msgType: 'progress', progress: 8, stage: 'Ищем речь' });
    const parts = recognize(wave);
    if (parts.length === 0) {
      throw new Error('В файле не удалось найти разборчивую речь');
    }
    workerPort.postMessage({ msgType: 'progress', progress: 80, stage: 'Разделяем спикеров' });
    let speakers: OfflineSpeakerDiarizationSegment[] = [];
    try {
      speakers = await diarizer.processAsync(wave.samples, (done: number, total: number) => {
        const progress = total > 0 ? 80 + done / total * 18 : 80;
        workerPort.postMessage({ msgType: 'progress', progress, stage: 'Разделяем спикеров' });
      });
    } catch (error) {
      console.warn(`Speaker diarization skipped: ${error}`);
    }
    const text = readable(parts, speakers);
    workerPort.postMessage({
      msgType: 'done',
      progress: 100,
      text,
      duration: wave.samples.length / wave.sampleRate,
      speakerCount: countSpeakers(speakers)
    });
  } catch (error) {
    const message = error instanceof Error ? error.message : 'Не удалось обработать файл';
    workerPort.postMessage({ msgType: 'error', message });
  }
}

function countSpeakers(segments: OfflineSpeakerDiarizationSegment[]): number {
  let maxSpeaker = -1;
  for (let i = 0; i < segments.length; i++) {
    maxSpeaker = Math.max(maxSpeaker, segments[i].speaker);
  }
  return maxSpeaker + 1;
}

workerPort.onmessage = (event: MessageEvents): void => {
  const type = event.data['msgType'] as string;
  if (type === 'init') {
    try {
      const context = event.data['context'] as Context;
      workerPort.postMessage({ msgType: 'init-progress', stage: 'Подготовка' });
      vad = initVad(context);
      recognizer = initRecognizer(context);
      diarizer = initDiarizer(context);
      workerPort.postMessage({ msgType: 'ready' });
    } catch (error) {
      const message = error instanceof Error ? error.message : 'Не удалось подготовить приложение';
      workerPort.postMessage({ msgType: 'error', message });
    }
  } else if (type === 'transcribe') {
    const filename = event.data['filename'] as string;
    transcribe(filename);
  }
};

workerPort.onmessageerror = (_event: MessageEvents): void => {
  workerPort.postMessage({ msgType: 'error', message: 'Ошибка передачи данных' });
};

workerPort.onerror = (event: ErrorEvent): void => {
  workerPort.postMessage({ msgType: 'error', message: event.message });
};

