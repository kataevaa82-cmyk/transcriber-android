import worker, { MessageEvents } from '@ohos.worker';
import { BusinessError, pasteboard, request } from '@kit.BasicServicesKit';
import { picker, fileIo } from '@kit.CoreFileKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { common, wantAgent, Want, wantConstant } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { MP4Parser, ICallBack } from '@ohos/mp4parser';
import { createDocx } from '../utils/DocxExporter';

const PURPLE: string = '#7657F4';
const INK: string = '#211E35';
const MUTED: string = '#716D82';
const SURFACE: string = '#FFFFFF';
const PAGE: string = '#F6F6FA';

function utf8(value: string): Uint8Array {
  const bytes: number[] = [];
  for (let i = 0; i < value.length; i++) {
    let code = value.charCodeAt(i);
    if (code >= 0xD800 && code <= 0xDBFF && i + 1 < value.length) {
      const low = value.charCodeAt(++i);
      code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00);
    }
    if (code < 0x80) {
      bytes.push(code);
    } else if (code < 0x800) {
      bytes.push(0xC0 | (code >> 6), 0x80 | (code & 63));
    } else if (code < 0x10000) {
      bytes.push(0xE0 | (code >> 12), 0x80 | ((code >> 6) & 63), 0x80 | (code & 63));
    } else {
      bytes.push(0xF0 | (code >> 18), 0x80 | ((code >> 12) & 63),
        0x80 | ((code >> 6) & 63), 0x80 | (code & 63));
    }
  }
  return new Uint8Array(bytes);
}

@Entry
@Component
struct Index {
  @State modelsReady: boolean = false;
  @State selectedUri: string = '';
  @State selectedName: string = '';
  @State phase: string = 'loading';
  @State stage: string = 'Подготовка';
  @State progress: number = 0;
  @State resultText: string = '';
  @State duration: number = 0;
  @State speakerCount: number = 0;
  @State savedUri: string = '';
  @State savedType: string = '';
  @State savedLabel: string = '';
  @State importMode: number = 0;
  @State linkValue: string = '';
  @State downloading: boolean = false;
  private selectedFromDrive: boolean = false;
  private workerInstance?: worker.ThreadWorker;
  private readonly workerScript: string = 'entry/ets/workers/NonStreamingAsrWithVadWorker.ets';
  private waveLevels: number[] = [16, 30, 46, 24, 54, 36, 20, 44, 58, 28, 40, 18, 49, 32, 22, 42, 26, 51, 20, 37, 25, 45];

  aboutToAppear(): void {
    this.workerInstance = new worker.ThreadWorker(this.workerScript, { name: 'Local transcription' });
    this.workerInstance.onmessage = (event: MessageEvents): void => {
      const type = event.data['msgType'] as string;
      if (type === 'ready') {
        this.modelsReady = true;
        if (!this.downloading) {
          this.phase = 'idle';
          this.stage = '';
        }
      } else if (type === 'progress') {
        this.progress = event.data['progress'] as number;
        this.stage = event.data['stage'] as string;
      } else if (type === 'done') {
        this.resultText = event.data['text'] as string;
        this.duration = event.data['duration'] as number;
        this.speakerCount = event.data['speakerCount'] as number;
        this.progress = 100;
        this.phase = 'done';
        this.stage = 'Готово';
        this.stopBackgroundTask();
      } else if (type === 'error') {
        this.fail(event.data['message'] as string);
      }
    };
    this.workerInstance.postMessage({ msgType: 'init', context: getContext() });
  }

  private async selectMedia(): Promise<void> {
    if (this.isRunning()) {
      return;
    }
    try {
      const options = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 1;
      options.fileSuffixFilters = [
        '.wav', '.mp3', '.m4a', '.aac', '.ogg', '.opus', '.flac', '.wma', '.amr',
        '.mp4', '.mkv', '.mov', '.avi', '.webm', '.3gp', '.m4v', '.mpeg', '.mpg'
      ];
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const documentPicker = new picker.DocumentViewPicker(context);
      const result = await documentPicker.select(options);
      if (result.length === 0) {
        return;
      }
      this.selectedUri = result[0];
      this.selectedName = this.nameFromUri(result[0]);
      this.selectedFromDrive = false;
      this.phase = 'idle';
      this.resultText = '';
      this.savedUri = '';
      this.progress = 0;
    } catch (error) {
      const err = error as BusinessError;
      if (err.code !== 13900012) {
        this.toast('Не удалось выбрать файл');
      }
    }
  }

  private nameFromUri(uri: string): string {
    const clean = uri.split('?')[0];
    const last = clean.substring(clean.lastIndexOf('/') + 1);
    try {
      return decodeURIComponent(last.length > 0 ? last : 'медиафайл');
    } catch (_error) {
      return last.length > 0 ? last : 'медиафайл';
    }
  }

  private driveId(value: string): string {
    const fileMarker = '/file/d/';
    const markerIndex = value.indexOf(fileMarker);
    if (markerIndex >= 0) {
      const start = markerIndex + fileMarker.length;
      const tail = value.substring(start);
      const end = tail.search(/[/?#&]/);
      return end >= 0 ? tail.substring(0, end) : tail;
    }
    const queryMarker = value.indexOf('id=');
    if (queryMarker >= 0) {
      const tail = value.substring(queryMarker + 3);
      const end = tail.search(/[&#]/);
      return end >= 0 ? tail.substring(0, end) : tail;
    }
    return '';
  }

  private normalizedLink(value: string): string {
    const clean = value.trim();
    if (!clean.toLowerCase().startsWith('https://')) {
      return '';
    }
    const hostTail = clean.substring(8);
    const hostEnd = hostTail.search(/[/?#]/);
    const hostWithPort = (hostEnd >= 0 ? hostTail.substring(0, hostEnd) : hostTail).toLowerCase();
    const host = hostWithPort.split(':')[0];
    if (host === 'localhost' || host === '127.0.0.1' || host === '::1' || host.startsWith('169.254.')) {
      return '';
    }
    if (host === 'drive.google.com' || host === 'drive.usercontent.google.com') {
      const id = this.driveId(clean);
      if (id.length === 0) {
        return '';
      }
      return `https://drive.usercontent.google.com/download?id=${encodeURIComponent(id)}&export=download&confirm=t`;
    }
    return clean;
  }

  private nameFromLink(value: string): string {
    const lower = value.toLowerCase();
    if (lower.indexOf('drive.google.com') >= 0 || lower.indexOf('drive.usercontent.google.com') >= 0) {
      return 'Файл из Google Drive';
    }
    const name = this.nameFromUri(value);
    return name.indexOf('.') > 0 ? name : `${name}.media`;
  }

  private extensionFromName(name: string): string {
    const dot = name.lastIndexOf('.');
    if (dot < 0 || dot === name.length - 1) {
      return '.media';
    }
    const extension = name.substring(dot).toLowerCase();
    return extension.length <= 8 ? extension : '.media';
  }

  private async downloadLink(): Promise<void> {
    if (this.isRunning()) {
      return;
    }
    const sourceLink = this.linkValue.trim();
    const downloadUrl = this.normalizedLink(sourceLink);
    if (downloadUrl.length === 0) {
      this.toast('Вставьте корректную публичную HTTPS-ссылку на файл');
      return;
    }
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const displayName = this.nameFromLink(sourceLink);
    const downloadPath = `${context.cacheDir}/link_${Date.now()}${this.extensionFromName(displayName)}`;
    this.selectedUri = '';
    this.selectedName = '';
    this.resultText = '';
    this.savedUri = '';
    this.downloading = true;
    this.phase = 'running';
    this.stage = 'Загружаем файл';
    this.progress = 2;
    await this.startBackgroundTask();
    try {
      const task = await request.downloadFile(context, { url: downloadUrl, filePath: downloadPath });
      task.on('progress', (receivedSize: number, totalSize: number): void => {
        this.progress = totalSize > 0 ? Math.min(95, Math.max(3, receivedSize * 95 / totalSize)) : 12;
      });
      task.on('complete', (): void => {
        try {
          if (fileIo.statSync(downloadPath).size <= 0) {
            this.fail('Ссылка не вернула файл');
            return;
          }
          this.selectedUri = downloadPath;
          this.selectedName = displayName;
          this.selectedFromDrive = sourceLink.toLowerCase().indexOf('drive.google.com') >= 0 ||
            sourceLink.toLowerCase().indexOf('drive.usercontent.google.com') >= 0;
          this.downloading = false;
          this.phase = this.modelsReady ? 'idle' : 'loading';
          this.stage = this.modelsReady ? '' : 'Подготовка';
          this.progress = 0;
          this.stopBackgroundTask();
          this.toast('Файл загружен');
        } catch (_error) {
          this.fail('Не удалось открыть загруженный файл');
        }
      });
      task.on('fail', (_errorCode: number): void => {
        this.fail(this.isGoogleDriveLink(sourceLink) ?
          'Google Drive не отдал файл. Откройте доступ по ссылке' : 'Не удалось загрузить файл по ссылке');
      });
    } catch (_error) {
      this.fail(this.isGoogleDriveLink(sourceLink) ?
        'Google Drive не отдал файл. Откройте доступ по ссылке' : 'Не удалось загрузить файл по ссылке');
    }
  }

  private isGoogleDriveLink(value: string): boolean {
    const lower = value.toLowerCase();
    return lower.indexOf('drive.google.com') >= 0 || lower.indexOf('drive.usercontent.google.com') >= 0;
  }

  private extension(): string {
    const dot = this.selectedName.lastIndexOf('.');
    if (dot < 0 || dot === this.selectedName.length - 1) {
      return '.media';
    }
    return this.selectedName.substring(dot).toLowerCase();
  }

  private async start(): Promise<void> {
    if (!this.modelsReady || this.selectedUri.length === 0 || this.isRunning()) {
      return;
    }
    this.resultText = '';
    this.savedUri = '';
    this.progress = 2;
    this.phase = 'running';
    this.stage = 'Подготавливаем файл';
    await this.startBackgroundTask();
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const sourcePath = `${context.cacheDir}/source_${Date.now()}${this.extension()}`;
      const wavePath = `${context.cacheDir}/speech_${Date.now()}.wav`;
      this.copyToCache(this.selectedUri, sourcePath);
      this.progress = 5;
      this.stage = 'Извлекаем звук';
      const callback: ICallBack = {
        callBackResult: (code: number): void => {
          if (code !== 0) {
            this.fail(this.selectedFromDrive ?
              'Google Drive не отдал файл. Откройте доступ по ссылке или скачайте файл на телефон' :
              'Не удалось извлечь звук из этого файла');
            return;
          }
          this.progress = 8;
          this.stage = 'Ищем речь';
          if (this.workerInstance) {
            this.workerInstance.postMessage({ msgType: 'transcribe', filename: wavePath });
          } else {
            this.fail('Обработка не запустилась');
          }
        }
      };
      const command = `ffmpeg -y -i "${sourcePath}" -vn -ac 1 -ar 16000 -c:a pcm_s16le "${wavePath}"`;
      MP4Parser.ffmpegCmd(command, callback);
    } catch (error) {
      const err = error as BusinessError;
      this.fail(err.message.length > 0 ? err.message : 'Не удалось открыть файл');
    }
  }

  private copyToCache(uri: string, targetPath: string): void {
    const source = fileIo.openSync(uri, fileIo.OpenMode.READ_ONLY);
    const target = fileIo.openSync(targetPath,
      fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
    fileIo.copyFileSync(source.fd, target.fd);
    fileIo.closeSync(source);
    fileIo.closeSync(target);
  }

  private isRunning(): boolean {
    return this.phase === 'running';
  }

  private fail(message: string): void {
    this.downloading = false;
    this.phase = 'error';
    this.stage = message;
    this.progress = 0;
    this.stopBackgroundTask();
  }

  private async startBackgroundTask(): Promise<void> {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const info: wantAgent.WantAgentInfo = {
        wants: [{ bundleName: context.abilityInfo.bundleName, abilityName: context.abilityInfo.name }],
        operationType: wantAgent.OperationType.START_ABILITY,
        requestCode: 100,
        wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      };
      const agent = await wantAgent.getWantAgent(info);
      await backgroundTaskManager.startBackgroundRunning(
        context, backgroundTaskManager.BackgroundMode.DATA_TRANSFER, agent);
    } catch (error) {
      console.warn(`Background task unavailable: ${error}`);
    }
  }

  private async stopBackgroundTask(): Promise<void> {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      await backgroundTaskManager.stopBackgroundRunning(context);
    } catch (_error) {
    }
  }

  private baseName(): string {
    const dot = this.selectedName.lastIndexOf('.');
    const raw = dot > 0 ? this.selectedName.substring(0, dot) : this.selectedName;
    return raw.replace(/[\\/:*?"<>|]/g, '_');
  }

  private async saveText(asDocx: boolean): Promise<void> {
    if (this.resultText.length === 0) {
      return;
    }
    const extension = asDocx ? '.docx' : '.txt';
    const fileName = `${this.baseName()} — транскрипция${extension}`;
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = [fileName];
      const documentPicker = new picker.DocumentViewPicker(context);
      const result = await documentPicker.save(options);
      if (result.length === 0) {
        return;
      }
      const heading = `Транскрипция — ${this.selectedName}`;
      const data = asDocx ? createDocx(heading, this.resultText) : utf8(`${heading}\n\n${this.resultText}\n`);
      const target = fileIo.openSync(result[0], fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(target.fd, data.buffer);
      fileIo.closeSync(target);
      this.savedUri = result[0];
      this.savedType = asDocx ?
        'application/vnd.openxmlformats-officedocument.wordprocessingml.document' : 'general.plain-text';
      this.savedLabel = asDocx ? 'DOCX' : 'TXT';
      this.toast(`${this.savedLabel} сохранён`);
    } catch (error) {
      const err = error as BusinessError;
      if (err.code !== 13900012) {
        this.toast('Не удалось сохранить файл');
      }
    }
  }

  private copyResult(): void {
    const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.resultText);
    pasteboard.getSystemPasteboard().setData(data).then((): void => {
      this.toast('Текст скопирован');
    }).catch((): void => {
      this.toast('Не удалось скопировать');
    });
  }

  private async openSaved(): Promise<void> {
    if (this.savedUri.length === 0) {
      return;
    }
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const want: Want = {
        action: 'ohos.want.action.viewData',
        uri: this.savedUri,
        type: this.savedType,
        flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION,
        parameters: { 'ohos.ability.params.showDefaultPicker': true }
      };
      await context.startAbility(want);
    } catch (_error) {
      this.toast('На телефоне не найдено приложение для открытия файла');
    }
  }

  private toast(message: string): void {
    promptAction.showToast({ message, duration: 2200 });
  }

  private formatDuration(seconds: number): string {
    const total = Math.floor(seconds);
    const h = Math.floor(total / 3600);
    const m = Math.floor((total % 3600) / 60);
    const s = total % 60;
    if (h > 0) {
      return `${h} ч ${m} мин`;
    }
    return m > 0 ? `${m} мин ${s} сек` : `${s} сек`;
  }

  @Builder
  Logo(): void {
    Row({ space: 4 }) {
      ForEach([16, 28, 40, 24, 34, 19], (height: number, index: number): void => {
        Column()
          .width(4)
          .height(height)
          .borderRadius(3)
          .backgroundColor(index === 2 || index === 3 ? '#55E6C1' : '#FFFFFF');
      });
    }
    .width(50)
    .height(50)
    .justifyContent(FlexAlign.Center)
    .backgroundColor('#2FFFFFFF')
    .borderRadius(16);
  }

  @Builder
  Hero(): void {
    Column() {
      Row() {
        this.Logo();
        Text('Транскрибатор')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor('#FFFFFF')
          .margin({ left: 13 });
      }.width('100%').alignItems(VerticalAlign.Center);

      Text('Из аудио и видео —\nв готовый текст')
        .fontSize(33)
        .fontWeight(FontWeight.Bold)
        .fontColor('#FFFFFF')
        .lineHeight(38)
        .width('100%')
        .margin({ top: 24 });

      Text('Выберите запись или вставьте ссылку. Всё остальное приложение сделает в фоне.')
        .fontSize(16)
        .fontColor('#DDD8EE')
        .lineHeight(23)
        .width('100%')
        .margin({ top: 12 });

      Row() {
        ForEach(this.waveLevels, (height: number, index: number): void => {
          Column()
            .width(5)
            .height(height)
            .borderRadius(3)
            .backgroundColor(index % 5 === 0 ? '#55E6C1' : '#987EFF');
        });
      }
      .width('100%')
      .height(68)
      .justifyContent(FlexAlign.SpaceAround)
      .alignItems(VerticalAlign.Center)
      .padding({ left: 8, right: 8 })
      .margin({ top: 22 })
      .backgroundColor('#18FFFFFF')
      .borderRadius(20);
    }
    .width('100%')
    .padding(23)
    .borderRadius(30)
    .linearGradient({ angle: 135, colors: [['#171329', 0], ['#3E297B', 0.55], ['#7657F4', 1]] })
    .shadow({ radius: 20, color: '#2D1B1656', offsetY: 9 });
  }

  @Builder
  FileCard(): void {
    Column() {
      Text('АУДИО И ВИДЕО')
        .fontSize(12)
        .fontWeight(FontWeight.Bold)
        .fontColor(PURPLE)
        .letterSpacing(1.2)
        .width('100%');

      Row() {
        Button('Файл')
          .layoutWeight(1)
          .height(42)
          .fontSize(14)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.importMode === 0 ? '#FFFFFF' : MUTED)
          .backgroundColor(this.importMode === 0 ? PURPLE : '#F1EFF6')
          .borderRadius(13)
          .onClick((): void => { if (!this.isRunning()) { this.importMode = 0; } });
        Button('Ссылка')
          .layoutWeight(1)
          .height(42)
          .fontSize(14)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.importMode === 1 ? '#FFFFFF' : MUTED)
          .backgroundColor(this.importMode === 1 ? PURPLE : '#F1EFF6')
          .borderRadius(13)
          .onClick((): void => { if (!this.isRunning()) { this.importMode = 1; } });
      }
      .width('100%')
      .padding(4)
      .margin({ top: 14 })
      .backgroundColor('#F1EFF6')
      .borderRadius(16);

      Row() {
        Text(this.selectedFromDrive ? '☁' :
          this.selectedName.length > 0 && this.selectedName.toLowerCase().match(/\.(mp4|mkv|mov|avi|webm|3gp|m4v)$/) ? '▶' : '♪')
          .fontSize(23)
          .fontWeight(FontWeight.Bold)
          .fontColor(PURPLE)
          .textAlign(TextAlign.Center)
          .width(62)
          .height(62)
          .backgroundColor('#F0ECFF')
          .borderRadius(20);
        Column({ space: 6 }) {
          Text(this.selectedName.length > 0 ? this.selectedName : 'Добавьте файл')
            .fontSize(17)
            .fontWeight(FontWeight.Bold)
            .fontColor(INK)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%');
          Text(this.selectedName.length > 0 ? 'Файл готов к обработке' :
            this.importMode === 0 ? 'Нажмите, чтобы выбрать запись' : 'Вставьте ссылку ниже')
            .fontSize(13)
            .fontColor(MUTED)
            .width('100%');
        }.layoutWeight(1).alignItems(HorizontalAlign.Start).margin({ left: 15 });
      }.width('100%').alignItems(VerticalAlign.Center).margin({ top: 17, bottom: 18 });

      if (this.importMode === 0) {
        Button('Выбрать файл')
          .width('100%')
          .height(52)
          .fontSize(15)
          .fontWeight(FontWeight.Bold)
          .fontColor(PURPLE)
          .backgroundColor('#FFFFFF')
          .border({ width: 1, color: '#D6CDF8' })
          .borderRadius(17)
          .enabled(!this.isRunning())
          .onClick((): void => { this.selectMedia(); });
      } else {
        TextInput({ placeholder: 'Вставьте ссылку на аудио или видео', text: this.linkValue })
          .width('100%')
          .height(52)
          .fontSize(14)
          .fontColor(INK)
          .placeholderColor('#918CA1')
          .backgroundColor('#F8F7FB')
          .border({ width: 1, color: '#DDD8EA' })
          .borderRadius(17)
          .padding({ left: 15, right: 15 })
          .enabled(!this.isRunning())
          .onChange((value: string): void => { this.linkValue = value; });
        Text('Подходит публичная ссылка Google Drive или прямая ссылка на файл')
          .width('100%')
          .fontSize(12)
          .fontColor(MUTED)
          .lineHeight(17)
          .margin({ top: 7, bottom: 9 });
        Button(this.downloading ? 'Загружаем…' : 'Загрузить по ссылке')
          .width('100%')
          .height(52)
          .fontSize(15)
          .fontWeight(FontWeight.Bold)
          .fontColor(PURPLE)
          .backgroundColor('#FFFFFF')
          .border({ width: 1, color: '#D6CDF8' })
          .borderRadius(17)
          .enabled(!this.isRunning() && this.linkValue.trim().length > 0)
          .opacity(!this.isRunning() && this.linkValue.trim().length > 0 ? 1 : 0.55)
          .onClick((): void => { this.downloadLink(); });
      }

      Button(this.isRunning() ? 'Идёт обработка' : 'Создать текст')
        .width('100%')
        .height(56)
        .margin({ top: 11 })
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .fontColor('#FFFFFF')
        .linearGradient({ angle: 90, colors: [['#694FFF', 0], ['#9255F0', 1]] })
        .borderRadius(17)
        .enabled(this.modelsReady && this.selectedUri.length > 0 && !this.isRunning())
        .opacity(this.modelsReady && this.selectedUri.length > 0 && !this.isRunning() ? 1 : 0.48)
        .onClick((): void => { this.start(); });
    }
    .width('100%')
    .padding(20)
    .backgroundColor(SURFACE)
    .borderRadius(25)
    .border({ width: 1, color: '#ECE9F2' })
    .shadow({ radius: 12, color: '#12000000', offsetY: 4 });
  }

  @Builder
  ProgressCard(): void {
    Column() {
      Row() {
        Text(this.stage)
          .fontSize(17)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.phase === 'error' ? '#B42318' : INK)
          .layoutWeight(1);
        Text(this.phase === 'error' ? '!' : `${Math.round(this.progress)}%`)
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.phase === 'error' ? '#B42318' : PURPLE);
      }.width('100%');
      Progress({ value: this.progress, total: 100, type: ProgressType.Capsule })
        .width('100%')
        .height(10)
        .color(this.phase === 'error' ? '#E04F5F' : PURPLE)
        .backgroundColor('#ECE9F4')
        .margin({ top: 14 });
      Text(this.phase === 'error' ? 'Проверьте файл или ссылку и попробуйте ещё раз.' :
        'Можно свернуть приложение — обработка продолжится.')
        .fontSize(13)
        .fontColor(MUTED)
        .lineHeight(19)
        .width('100%')
        .margin({ top: 13 });
    }
    .width('100%')
    .padding(20)
    .backgroundColor(SURFACE)
    .borderRadius(25)
    .border({ width: 1, color: '#ECE9F2' });
  }

  @Builder
  ResultCard(): void {
    Column() {
      Text('✓')
        .fontSize(34)
        .fontWeight(FontWeight.Bold)
        .fontColor('#20B58F')
        .textAlign(TextAlign.Center)
        .width(72)
        .height(72)
        .backgroundColor('#E8FCF6')
        .borderRadius(36);
      Text('Текст готов')
        .fontSize(26)
        .fontWeight(FontWeight.Bold)
        .fontColor(INK)
        .margin({ top: 14 });
      Text(`${this.formatDuration(this.duration)}${this.speakerCount > 1 ? ` · спикеров: ${this.speakerCount}` : ''}`)
        .fontSize(13)
        .fontColor(MUTED)
        .margin({ top: 7, bottom: 21 });

      Button('Сохранить DOCX')
        .width('100%').height(54).fontSize(15).fontWeight(FontWeight.Bold).fontColor('#FFFFFF')
        .linearGradient({ angle: 90, colors: [['#694FFF', 0], ['#9255F0', 1]] })
        .borderRadius(17)
        .onClick((): void => { this.saveText(true); });
      Row({ space: 10 }) {
        Button('Сохранить TXT')
          .layoutWeight(1).height(50).fontSize(14).fontWeight(FontWeight.Bold).fontColor(PURPLE)
          .backgroundColor('#FFFFFF').border({ width: 1, color: '#D6CDF8' }).borderRadius(16)
          .onClick((): void => { this.saveText(false); });
        Button('Копировать')
          .layoutWeight(1).height(50).fontSize(14).fontWeight(FontWeight.Bold).fontColor(PURPLE)
          .backgroundColor('#FFFFFF').border({ width: 1, color: '#D6CDF8' }).borderRadius(16)
          .onClick((): void => { this.copyResult(); });
      }.width('100%').margin({ top: 10 });

      if (this.savedUri.length > 0) {
        Button(`Открыть файл ${this.savedLabel}`)
          .width('100%').height(52).margin({ top: 10 })
          .fontSize(15).fontWeight(FontWeight.Bold).fontColor('#13795B')
          .backgroundColor('#E8FCF6').borderRadius(16)
          .onClick((): void => { this.openSaved(); });
      }
    }
    .width('100%')
    .padding(21)
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(SURFACE)
    .borderRadius(25)
    .border({ width: 1, color: '#ECE9F2' })
    .shadow({ radius: 14, color: '#10000000', offsetY: 5 });
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
      Column().width('100%').height('100%').backgroundColor(PAGE);
      Scroll() {
        Column({ space: 17 }) {
          this.Hero();
          this.FileCard();
          if (this.phase === 'running' || this.phase === 'loading' || this.phase === 'error') {
            this.ProgressCard();
          }
          if (this.phase === 'done') {
            this.ResultCard();
          }
        }
        .width('100%')
        .maxWidth(620)
        .padding({ left: 16, right: 16, top: 16, bottom: 38 });
      }.width('100%').height('100%').align(Alignment.Top);
    }.width('100%').height('100%');
  }
}
