class ZipItem {
  name: string;
  data: Uint8Array;
  crc: number = 0;
  offset: number = 0;

  constructor(name: string, data: Uint8Array) {
    this.name = name;
    this.data = data;
    this.crc = crc32(data);
  }
}

class ByteWriter {
  bytes: number[] = [];

  u16(value: number): void {
    this.bytes.push(value & 255, (value >>> 8) & 255);
  }

  u32(value: number): void {
    this.bytes.push(value & 255, (value >>> 8) & 255, (value >>> 16) & 255, (value >>> 24) & 255);
  }

  append(data: Uint8Array): void {
    for (let i = 0; i < data.length; i++) {
      this.bytes.push(data[i]);
    }
  }

  result(): Uint8Array {
    return new Uint8Array(this.bytes);
  }
}

function utf8(value: string): Uint8Array {
  const out: number[] = [];
  for (let i = 0; i < value.length; i++) {
    let code = value.charCodeAt(i);
    if (code >= 0xD800 && code <= 0xDBFF && i + 1 < value.length) {
      const low = value.charCodeAt(++i);
      code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00);
    }
    if (code < 0x80) {
      out.push(code);
    } else if (code < 0x800) {
      out.push(0xC0 | (code >> 6), 0x80 | (code & 0x3F));
    } else if (code < 0x10000) {
      out.push(0xE0 | (code >> 12), 0x80 | ((code >> 6) & 0x3F), 0x80 | (code & 0x3F));
    } else {
      out.push(0xF0 | (code >> 18), 0x80 | ((code >> 12) & 0x3F),
        0x80 | ((code >> 6) & 0x3F), 0x80 | (code & 0x3F));
    }
  }
  return new Uint8Array(out);
}

function crc32(data: Uint8Array): number {
  let crc = 0xFFFFFFFF;
  for (let i = 0; i < data.length; i++) {
    crc ^= data[i];
    for (let bit = 0; bit < 8; bit++) {
      crc = (crc >>> 1) ^ ((crc & 1) !== 0 ? 0xEDB88320 : 0);
    }
  }
  return (crc ^ 0xFFFFFFFF) >>> 0;
}

function xmlEscape(value: string): string {
  return value.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;').replace(/'/g, '&apos;');
}

function paragraphs(text: string): string {
  const lines = text.split('\n');
  let xml = '';
  for (let i = 0; i < lines.length; i++) {
    if (lines[i].length === 0) {
      xml += '<w:p/>';
    } else {
      xml += '<w:p><w:r><w:rPr><w:sz w:val="24"/></w:rPr><w:t xml:space="preserve">' +
        xmlEscape(lines[i]) + '</w:t></w:r></w:p>';
    }
  }
  return xml;
}

function zip(items: ZipItem[]): Uint8Array {
  const writer = new ByteWriter();
  for (let i = 0; i < items.length; i++) {
    const item = items[i];
    const name = utf8(item.name);
    item.offset = writer.bytes.length;
    writer.u32(0x04034B50);
    writer.u16(20);
    writer.u16(0x0800);
    writer.u16(0);
    writer.u16(0);
    writer.u16(0);
    writer.u32(item.crc);
    writer.u32(item.data.length);
    writer.u32(item.data.length);
    writer.u16(name.length);
    writer.u16(0);
    writer.append(name);
    writer.append(item.data);
  }
  const centralOffset = writer.bytes.length;
  for (let i = 0; i < items.length; i++) {
    const item = items[i];
    const name = utf8(item.name);
    writer.u32(0x02014B50);
    writer.u16(20);
    writer.u16(20);
    writer.u16(0x0800);
    writer.u16(0);
    writer.u16(0);
    writer.u16(0);
    writer.u32(item.crc);
    writer.u32(item.data.length);
    writer.u32(item.data.length);
    writer.u16(name.length);
    writer.u16(0);
    writer.u16(0);
    writer.u16(0);
    writer.u16(0);
    writer.u32(0);
    writer.u32(item.offset);
    writer.append(name);
  }
  const centralSize = writer.bytes.length - centralOffset;
  writer.u32(0x06054B50);
  writer.u16(0);
  writer.u16(0);
  writer.u16(items.length);
  writer.u16(items.length);
  writer.u32(centralSize);
  writer.u32(centralOffset);
  writer.u16(0);
  return writer.result();
}

export function createDocx(title: string, transcript: string): Uint8Array {
  const contentTypes = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>' +
    '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">' +
    '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>' +
    '<Default Extension="xml" ContentType="application/xml"/>' +
    '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>' +
    '<Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>' +
    '</Types>';
  const rels = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>' +
    '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' +
    '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>' +
    '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/>' +
    '</Relationships>';
  const document = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>' +
    '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>' +
    '<w:p><w:r><w:rPr><w:b/><w:sz w:val="34"/></w:rPr><w:t>' + xmlEscape(title) +
    '</w:t></w:r></w:p><w:p/>' + paragraphs(transcript) +
    '<w:sectPr><w:pgSz w:w="11906" w:h="16838"/><w:pgMar w:top="1134" w:right="1134" w:bottom="1134" w:left="1134"/></w:sectPr>' +
    '</w:body></w:document>';
  const core = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>' +
    '<cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" ' +
    'xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>' + xmlEscape(title) +
    '</dc:title><dc:creator>Транскрибатор</dc:creator></cp:coreProperties>';
  const items: ZipItem[] = [
    new ZipItem('[Content_Types].xml', utf8(contentTypes)),
    new ZipItem('_rels/.rels', utf8(rels)),
    new ZipItem('word/document.xml', utf8(document)),
    new ZipItem('docProps/core.xml', utf8(core))
  ];
  return zip(items);
}

