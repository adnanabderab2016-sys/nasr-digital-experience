import { describe, expect, it } from "vitest";
import { assertImportFileSignature, detectCsvDialect, isXlsxFormulaCellMarker, parseXlsxFirstWorksheet, resolveXlsxSheetPath, StreamingCsvParser, validateCsvRow } from "@/lib/unified-import";

function concatBytes(parts: Uint8Array[]): Uint8Array {
  const totalLength = parts.reduce((sum, part) => sum + part.length, 0);
  const result = new Uint8Array(totalLength);
  let offset = 0;
  for (const part of parts) {
    result.set(part, offset);
    offset += part.length;
  }
  return result;
}

function crc32(bytes: Uint8Array): number {
  let value = 0xffffffff;
  for (let index = 0; index < bytes.length; index += 1) {
    value ^= bytes[index];
    for (let bit = 0; bit < 8; bit += 1) {
      value = (value & 1) !== 0 ? (value >>> 1) ^ 0xedb88320 : value >>> 1;
    }
  }
  return (value ^ 0xffffffff) >>> 0;
}

function createStoredZip(
  entries: Array<[string, string]>,
  corruptCrcFor?: string,
  oversizedUncompressedSizeFor?: string,
  oversizedUncompressedSize = 16 * 1024 * 1024 + 1,
): Blob {
  const encoder = new TextEncoder();
  const localParts: Uint8Array[] = [];
  const centralParts: Uint8Array[] = [];
  let localOffset = 0;
  let centralSize = 0;

  for (const [name, value] of entries) {
    const nameBytes = encoder.encode(name);
    const dataBytes = encoder.encode(value);
    const localHeader = new Uint8Array(30);
    const localView = new DataView(localHeader.buffer);
    localView.setUint32(0, 0x04034b50, true);
    localView.setUint16(4, 20, true);
    localView.setUint16(8, 0, true);
    localView.setUint16(10, 0, true);
    const declaredCrc32 = name === corruptCrcFor ? (crc32(dataBytes) ^ 0xffffffff) >>> 0 : crc32(dataBytes);
    const declaredUncompressedSize = name === oversizedUncompressedSizeFor ? oversizedUncompressedSize : dataBytes.length;
    localView.setUint32(14, declaredCrc32, true);
    localView.setUint32(18, dataBytes.length, true);
    localView.setUint32(22, declaredUncompressedSize, true);
    localView.setUint16(26, nameBytes.length, true);
    localView.setUint16(28, 0, true);
    localParts.push(localHeader, nameBytes, dataBytes);
    localOffset += localHeader.length + nameBytes.length + dataBytes.length;

    const centralHeader = new Uint8Array(46);
    const centralView = new DataView(centralHeader.buffer);
    centralView.setUint32(0, 0x02014b50, true);
    centralView.setUint16(4, 20, true);
    centralView.setUint16(6, 20, true);
    centralView.setUint16(8, 0, true);
    centralView.setUint16(10, 0, true);
    centralView.setUint32(16, declaredCrc32, true);
    centralView.setUint32(20, dataBytes.length, true);
    centralView.setUint32(24, declaredUncompressedSize, true);
    centralView.setUint16(28, nameBytes.length, true);
    centralView.setUint16(30, 0, true);
    centralView.setUint16(32, 0, true);
    centralView.setUint32(42, localOffset - localHeader.length - nameBytes.length - dataBytes.length, true);
    centralParts.push(centralHeader, nameBytes);
    centralSize += centralHeader.length + nameBytes.length;
  }

  const centralOffset = localOffset;
  const centralBytes = concatBytes(centralParts);
  const end = new Uint8Array(22);
  const endView = new DataView(end.buffer);
  endView.setUint32(0, 0x06054b50, true);
  endView.setUint16(4, 0, true);
  endView.setUint16(6, 0, true);
  endView.setUint16(8, entries.length, true);
  endView.setUint16(10, entries.length, true);
  endView.setUint32(12, centralSize, true);
  endView.setUint32(16, centralOffset, true);
  endView.setUint16(20, 0, true);
  return new Blob([...localParts, centralBytes, end] as BlobPart[]);
}


describe("delimited text import safety", () => {
  it("detects and streams TSV without losing leading-zero identifiers", async () => {
    const source = "item_code\tproduct_name\tquantity\r\n000125\tدقيق فاخر\t10.5\r\n";
    const bytes = new TextEncoder().encode(source);
    expect(() => assertImportFileSignature("tsv", bytes.subarray(0, 8))).not.toThrow();
    expect(detectCsvDialect(bytes).delimiter).toBe("\t");

    const parser = new StreamingCsvParser("\t");
    const rows: string[][] = [];
    await parser.push(new TextDecoder().decode(bytes), (row) => { rows.push(row); }, true);
    expect(rows).toEqual([
      ["item_code", "product_name", "quantity"],
      ["000125", "دقيق فاخر", "10.5"],
    ]);
  });

  it("accepts delimited TXT as text but rejects binary content disguised as TSV/TXT", () => {
    const source = new TextEncoder().encode("item_code;product_name\n000125;دقيق فاخر\n");
    expect(() => assertImportFileSignature("txt", source.subarray(0, 8))).not.toThrow();
    const zipSignature = new Uint8Array([0x50, 0x4b, 0x03, 0x04, 0, 0, 0, 0]);
    expect(() => assertImportFileSignature("tsv", zipSignature)).toThrow(/ليس CSV نصيًا/);
    expect(() => assertImportFileSignature("txt", zipSignature)).toThrow(/ليس CSV نصيًا/);
  });
});

describe("XLSX worksheet streaming", () => {

  it("reads worksheets from an XLSM package while ignoring the VBA project payload", async () => {
    const workbook = "<?xml version='1.0'?><workbook xmlns:r='http://schemas.openxmlformats.org/officeDocument/2006/relationships'><sheets><sheet name='Products' sheetId='1' r:id='rId1'/></sheets></workbook>";
    const relationships = "<Relationships><Relationship Id='rId1' Type='http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet' Target='worksheets/sheet1.xml'/></Relationships>";
    const worksheet = "<worksheet><sheetData><row r='1'><c r='A1' t='inlineStr'><is><t>item_code</t></is></c><c r='B1' t='inlineStr'><is><t>product_name</t></is></c></row><row r='2'><c r='A2' t='inlineStr'><is><t>000125</t></is></c><c r='B2' t='inlineStr'><is><t>دقيق فاخر</t></is></c></row></sheetData></worksheet>";
    const file = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", worksheet],
      ["xl/vbaProject.bin", "MACRO-CODE-MUST-REMAIN-UNREAD"],
    ]);
    const rows: string[][] = [];
    await expect(parseXlsxFirstWorksheet(file, (values) => { rows.push(values); })).resolves.toMatchObject({
      worksheetName: "Products",
      rowCount: 2,
    });
    expect(rows[1]).toEqual(["000125", "دقيق فاخر"]);
  });


  it("rejects incomplete and nested cell XML instead of silently dropping source cells", async () => {
    const workbook = "<?xml version='1.0'?><workbook xmlns:r='http://schemas.openxmlformats.org/officeDocument/2006/relationships'><sheets><sheet name='Products' sheetId='1' r:id='rId1'/></sheets></workbook>";
    const relationships = "<Relationships><Relationship Id='rId1' Type='http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet' Target='worksheets/sheet1.xml'/></Relationships>";
    const validHeader = "<row r='1'><c r='A1' t='inlineStr'><is><t>item_code</t></is></c></row>";
    const malformedRows = [
      "<row r='2'><c r='A2' t='inlineStr'><is><t>001</t></is></row>",
      "<row r='2'><c r='A2'><c r='B2'><v>001</v></c></c></row>",
      "<row r='2'><c r='A2'><v>001</v></orphan></row>",
      "<row r='2'><x:c r='A2'><x:v>001</x:v></x:c></row>",
    ];
    for (const malformedRow of malformedRows) {
      const worksheet = "<worksheet><sheetData>" + validHeader + malformedRow + "</sheetData></worksheet>";
      const file = createStoredZip([
        ["xl/workbook.xml", workbook],
        ["xl/_rels/workbook.xml.rels", relationships],
        ["xl/worksheets/sheet1.xml", worksheet],
      ]);
      await expect(parseXlsxFirstWorksheet(file, () => undefined)).rejects.toThrow();
    }
  });

  it("reads valid single-quoted XML attributes and rejects duplicate attribute names", async () => {
    const workbook = "<?xml version='1.0'?><workbook xmlns:r='http://schemas.openxmlformats.org/officeDocument/2006/relationships'><sheets><sheet name='Products' sheetId='1' r:id='rId1'/></sheets></workbook>";
    const relationships = "<Relationships><Relationship Id='rId1' Type='http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet' Target='worksheets/sheet1.xml'/></Relationships>";
    const worksheet = "<worksheet><sheetData><row r='1'><c r='A1' t='inlineStr'><is><t>رقم الصنف</t></is></c><c r='B1' t='inlineStr'><is><t>اسم الصنف</t></is></c></row><row r='2'><c r='A2' t='inlineStr'><is><t>000125</t></is></c><c r='B2' t='inlineStr'><is><t>دقيق فاخر</t></is></c></row></sheetData></worksheet>";
    const entries: Array<[string, string]> = [
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", worksheet],
    ];
    const rows: string[][] = [];
    const result = await parseXlsxFirstWorksheet(createStoredZip(entries), (values) => { rows.push(values); });
    expect(result.worksheetName).toBe("Products");
    expect(rows).toEqual([["رقم الصنف", "اسم الصنف"], ["000125", "دقيق فاخر"]]);

    const duplicateAttributeWorkbook = workbook.replace("name='Products'", "name='Products' name='Customers'");
    const malformed = createStoredZip([
      ["xl/workbook.xml", duplicateAttributeWorkbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", worksheet],
    ]);
    await expect(parseXlsxFirstWorksheet(malformed, () => undefined))
      .rejects.toThrow("خاصية XML مكررة: name");
  });

  it("reports hidden and veryHidden worksheets without silently treating them as imported sheets", async () => {
    const workbook = "<?xml version='1.0'?><workbook xmlns:r='http://schemas.openxmlformats.org/officeDocument/2006/relationships'><sheets>" +
      "<sheet name='Products' sheetId='1' state='visible' r:id='rId1'/>" +
      "<sheet name='Archive' sheetId='2' state='hidden' r:id='rId2'/>" +
      "<sheet name='Internal' sheetId='3' state='veryHidden' r:id='rId3'/>" +
      "</sheets></workbook>";
    const relationships = "<Relationships>" +
      "<Relationship Id='rId1' Type='http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet' Target='worksheets/sheet1.xml'/>" +
      "<Relationship Id='rId2' Type='http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet' Target='worksheets/sheet2.xml'/>" +
      "<Relationship Id='rId3' Type='http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet' Target='worksheets/sheet3.xml'/>" +
      "</Relationships>";
    const worksheet = "<worksheet><sheetData><row r='1'><c r='A1' t='inlineStr'><is><t>item_code</t></is></c></row></sheetData></worksheet>";
    const file = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", worksheet],
      ["xl/worksheets/sheet2.xml", worksheet],
      ["xl/worksheets/sheet3.xml", worksheet],
    ]);
    let callbackHiddenNames: string[] = [];
    const result = await parseXlsxFirstWorksheet(file, () => undefined, {
      onWorksheetSelected: (_selected, visible, hidden) => {
        expect(visible).toEqual(["Products"]);
        callbackHiddenNames = hidden;
      },
    });
    expect(result.worksheetNames).toEqual(["Products"]);
    expect(result.hiddenWorksheetNames).toEqual(["Archive", "Internal"]);
    expect(callbackHiddenNames).toEqual(["Archive", "Internal"]);
  });

  it("rejects duplicate visible worksheet names regardless of case and missing relationship IDs", async () => {
    const relationships = "<Relationships><Relationship Id='rId1' Type='http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet' Target='worksheets/sheet1.xml'/><Relationship Id='rId2' Type='http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet' Target='worksheets/sheet2.xml'/></Relationships>";
    const duplicateNames = "<?xml version='1.0'?><workbook xmlns:r='http://schemas.openxmlformats.org/officeDocument/2006/relationships'><sheets><sheet name='Products' sheetId='1' r:id='rId1'/><sheet name='products' sheetId='2' r:id='rId2'/></sheets></workbook>";
    const duplicateFile = createStoredZip([
      ["xl/workbook.xml", duplicateNames],
      ["xl/_rels/workbook.xml.rels", relationships],
    ]);
    await expect(parseXlsxFirstWorksheet(duplicateFile, () => undefined))
      .rejects.toThrow("أسماء أوراق مكررة");

    const missingRelationship = "<?xml version='1.0'?><workbook xmlns:r='http://schemas.openxmlformats.org/officeDocument/2006/relationships'><sheets><sheet name='Products' sheetId='1'/></sheets></workbook>";
    const missingIdFile = createStoredZip([
      ["xl/workbook.xml", missingRelationship],
      ["xl/_rels/workbook.xml.rels", relationships],
    ]);
    await expect(parseXlsxFirstWorksheet(missingIdFile, () => undefined))
      .rejects.toThrow("معرّف علاقة ورقة XLSX المرئية مفقود أو مكرر");
  });

  it("rejects reused relationship IDs and counts worksheet-name Unicode characters correctly", async () => {
    const duplicatedIds = "<?xml version='1.0'?><workbook xmlns:r='http://schemas.openxmlformats.org/officeDocument/2006/relationships'><sheets><sheet name='Products' sheetId='1' r:id='rId1'/><sheet name='Customers' sheetId='2' r:id='rId1'/></sheets></workbook>";
    const duplicateIdFile = createStoredZip([
      ["xl/workbook.xml", duplicatedIds],
      ["xl/_rels/workbook.xml.rels", "<Relationships/>"],
    ]);
    await expect(parseXlsxFirstWorksheet(duplicateIdFile, () => undefined))
      .rejects.toThrow("معرّف علاقة ورقة XLSX المرئية مفقود أو مكرر");

    const validUnicodeName = "😀".repeat(16);
    const workbook = "<?xml version='1.0'?><workbook xmlns:r='http://schemas.openxmlformats.org/officeDocument/2006/relationships'><sheets><sheet name='" + validUnicodeName + "' sheetId='1' r:id='rId1'/></sheets></workbook>";
    const relationships = "<Relationships><Relationship Id='rId1' Type='http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet' Target='worksheets/sheet1.xml'/></Relationships>";
    const worksheet = "<worksheet><sheetData><row r='1'><c r='A1' t='inlineStr'><is><t>item_code</t></is></c></row></sheetData></worksheet>";
    const unicodeFile = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", worksheet],
    ]);
    const parsed = await parseXlsxFirstWorksheet(unicodeFile, () => undefined);
    expect(parsed.worksheetName).toBe(validUnicodeName);

    const tooLongName = "😀".repeat(32);
    const oversizedNameWorkbook = "<?xml version='1.0'?><workbook xmlns:r='http://schemas.openxmlformats.org/officeDocument/2006/relationships'><sheets><sheet name='" + tooLongName + "' sheetId='1' r:id='rId1'/></sheets></workbook>";
    const oversizedNameFile = createStoredZip([
      ["xl/workbook.xml", oversizedNameWorkbook],
      ["xl/_rels/workbook.xml.rels", "<Relationships/>"],
    ]);
    await expect(parseXlsxFirstWorksheet(oversizedNameFile, () => undefined))
      .rejects.toThrow("يتجاوز حد 31 حرفًا");
  });

  it("rejects external worksheet relationships and workbook catalogs above the 128-sheet queue limit", async () => {
    const workbook = "<?xml version='1.0'?><workbook xmlns:r='http://schemas.openxmlformats.org/officeDocument/2006/relationships'><sheets><sheet name='Products' sheetId='1' r:id='rId1'/></sheets></workbook>";
    const externalRelationships = "<Relationships><Relationship Id='rId1' Type='http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet' Target='https://example.invalid/sheet.xml' TargetMode='External'/></Relationships>";
    const externalFile = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", externalRelationships],
    ]);
    await expect(parseXlsxFirstWorksheet(externalFile, () => undefined))
      .rejects.toThrow("روابط أوراق XLSX الخارجية غير مسموح بها");

    const sheets = Array.from({ length: 129 }, (_value, index) =>
      "<sheet name='Sheet" + (index + 1) + "' sheetId='" + (index + 1) + "' r:id='rId" + (index + 1) + "'/>",
    ).join("");
    const oversizedWorkbook = "<?xml version='1.0'?><workbook xmlns:r='http://schemas.openxmlformats.org/officeDocument/2006/relationships'><sheets>" + sheets + "</sheets></workbook>";
    const oversizedFile = createStoredZip([
      ["xl/workbook.xml", oversizedWorkbook],
      ["xl/_rels/workbook.xml.rels", "<Relationships/>"],
    ]);
    await expect(parseXlsxFirstWorksheet(oversizedFile, () => undefined))
      .rejects.toThrow("الحد الآمن البالغ 128 ورقة مرئية");
  });

  it("rejects literal XML 1.0 control characters in worksheet attributes and cell text", async () => {
    const workbook = "<?xml version='1.0'?><workbook xmlns:r='http://schemas.openxmlformats.org/officeDocument/2006/relationships'><sheets><sheet name='Products' sheetId='1' r:id='rId1'/></sheets></workbook>";
    const relationships = "<Relationships><Relationship Id='rId1' Type='http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet' Target='worksheets/sheet1.xml'/></Relationships>";
    const worksheet = "<worksheet><sheetData><row r='1'><c r='A1' t='inlineStr'><is><t>item_code</t></is></c></row><row r='2'><c r='A2' t='inlineStr'><is><t>000125</t></is></c></row></sheetData></worksheet>";

    const invalidAttributeWorkbook = workbook.replace("Products", "Products" + String.fromCharCode(1));
    const invalidAttributeFile = createStoredZip([
      ["xl/workbook.xml", invalidAttributeWorkbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", worksheet],
    ]);
    await expect(parseXlsxFirstWorksheet(invalidAttributeFile, () => undefined))
      .rejects.toThrow("محرف خارج نطاق XML 1.0");

    const invalidCellText = worksheet.replace("000125", "000125" + String.fromCharCode(1));
    const invalidCellFile = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", invalidCellText],
    ]);
    await expect(parseXlsxFirstWorksheet(invalidCellFile, () => undefined))
      .rejects.toThrow("محرف خارج نطاق XML 1.0");
  });


  it("ignores markup inside XML comments and preserves CDATA text across worksheet chunks", async () => {
    const workbook = "<?xml version='1.0'?><workbook xmlns:r='http://schemas.openxmlformats.org/officeDocument/2006/relationships'><sheets><sheet name='Products' sheetId='1' r:id='rId1'/></sheets></workbook>";
    const relationships = "<Relationships><Relationship Id='rId1' Type='http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet' Target='worksheets/sheet1.xml'/></Relationships>";
    const longComment = "<!--" + "x".repeat(70_000) +
      "</row><row r='99'><c r='A99' t='inlineStr'><is><t>999999</t></is></c></row> -->";
    const longProcessingInstruction = "<?vendor " + "x".repeat(70_000) +
      "</row><row r='98'><c r='A98' t='inlineStr'><is><t>888888</t></is></c></row> ?>";
    const worksheet = "<worksheet><sheetData>" +
      "<row r='1'><c r='A1' t='inlineStr'><is><t>item_code</t></is></c>" +
      "<c r='B1' t='inlineStr'><is><t>product_name</t></is></c>" + longComment + longProcessingInstruction + "</row>" +
      "<row r='2'><c r='A2' t='inlineStr'><is><t>000125</t></is></c>" +
      "<!-- <c r='B2' t='inlineStr'><is><t>INJECTED</t></is></c> -->" +
      "<c r='B2' t='inlineStr'><is><t><![CDATA[قمح <فاخر>]]></t></is></c></row>" +
      "</sheetData></worksheet>";
    const file = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", worksheet],
    ]);
    const rows: string[][] = [];
    const result = await parseXlsxFirstWorksheet(file, (values) => { rows.push(values); });
    expect(result.rowCount).toBe(2);
    expect(rows).toEqual([
      ["item_code", "product_name"],
      ["000125", "قمح <فاخر>"],
    ]);
  });

  it("decodes standard XML entities and rejects unknown or invalid character references", async () => {
    const workbook = "<?xml version='1.0'?><workbook xmlns:r='http://schemas.openxmlformats.org/officeDocument/2006/relationships'><sheets><sheet name='Products &amp; Stock' sheetId='1' r:id='rId1'/></sheets></workbook>";
    const relationships = "<Relationships><Relationship Id='rId1' Type='http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet' Target='worksheets/sheet1.xml'/></Relationships>";
    const validWorksheet = "<worksheet><sheetData><row r='1'><c r='A1' t='inlineStr'><is><t>ملح &amp; سكر</t></is></c></row></sheetData></worksheet>";
    const validFile = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", validWorksheet],
    ]);
    const rows: string[][] = [];
    const parsed = await parseXlsxFirstWorksheet(validFile, (values) => { rows.push(values); });
    expect(parsed.worksheetName).toBe("Products & Stock");
    expect(rows).toEqual([["ملح & سكر"]]);

    const unknownEntity = validWorksheet.replace("&amp;", "&untrusted;");
    const unknownFile = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", unknownEntity],
    ]);
    await expect(parseXlsxFirstWorksheet(unknownFile, () => undefined))
      .rejects.toThrow("كيان XML غير معروف أو غير مدعوم");

    const invalidCodePoint = validWorksheet.replace("&amp;", "&#0;");
    const invalidFile = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", invalidCodePoint],
    ]);
    await expect(parseXlsxFirstWorksheet(invalidFile, () => undefined))
      .rejects.toThrow("مرجع محرف خارج نطاق XML 1.0");

    const unescapedAmpersand = validWorksheet.replace("&amp;", "&");
    const unescapedFile = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", unescapedAmpersand],
    ]);
    await expect(parseXlsxFirstWorksheet(unescapedFile, () => undefined))
      .rejects.toThrow("علامة كيان XML غير مكتملة أو غير مهروبة");
  });

  it("emits worksheet rows across stream boundaries without materializing the full worksheet XML", async () => {
    const workbook = '<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Products" sheetId="1" r:id="rId1"/></sheets></workbook>';
    const relationships = '<Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>';
    const longComment = "<!--" + "x".repeat(70_000) + "-->";
    const worksheet = '<worksheet><sheetData>' +
      '<row r="1"><c r="A1" t="inlineStr"><is><t>رقم الصنف</t></is></c><c r="B1" t="inlineStr"><is><t>اسم الصنف</t></is></c>' + longComment + '</row>' +
      '<row r="2"><c r="A2" t="inlineStr"><is><t>000125</t></is></c><c r="B2" t="inlineStr"><is><t>دقيق فاخر</t></is></c></row>' +
      '</sheetData></worksheet>';
    const file = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", worksheet],
    ]);
    const rows: Array<{ values: string[]; sourceRowNumber?: number }> = [];
    const result = await parseXlsxFirstWorksheet(file, (values, sourceRowNumber) => {
      rows.push({ values, sourceRowNumber });
    });
    expect(result.worksheetName).toBe("Products");
    expect(result.worksheetNames).toEqual(["Products"]);
    expect(result.rowCount).toBe(2);
    expect(rows.map((row) => row.values)).toEqual([
      ["رقم الصنف", "اسم الصنف"],
      ["000125", "دقيق فاخر"],
    ]);
    expect(rows.map((row) => row.sourceRowNumber)).toEqual([1, 2]);
  });

  it("preserves physical worksheet row numbers and rejects formula cached values", async () => {
    const workbook = '<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Products" sheetId="1" r:id="rId1"/></sheets></workbook>';
    const relationships = '<Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>';
    const worksheet = '<worksheet><sheetData>' +
      '<row r="1"><c r="A1" t="inlineStr"><is><t>item_code</t></is></c><c r="B1" t="inlineStr"><is><t>product_name</t></is></c></row>' +
      '<row r="7"><c r="A7" t="inlineStr"><is><t>000125</t></is></c><c r="B7"><f>1+1</f><v>987654321</v></c></row>' +
      '</sheetData></worksheet>';
    const file = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", worksheet],
    ]);
    const rows: Array<{ values: string[]; sourceRowNumber?: number }> = [];
    const result = await parseXlsxFirstWorksheet(file, (values, sourceRowNumber) => {
      rows.push({ values, sourceRowNumber });
    });

    expect(result.rowCount).toBe(2);
    expect(rows).toHaveLength(2);
    expect(rows[1].sourceRowNumber).toBe(7);
    expect(isXlsxFormulaCellMarker(rows[1].values[1])).toBe(true);
    expect(rows[1].values[1]).toBe("⟦صيغة Excel غير معتمدة: B7⟧");

    const rejected = validateCsvRow(rows[1].values, ["item_code", "product_name"], 7, "item_code");
    expect(rejected.status).toBe("rejected");
    expect(rejected.errors.join(" ")).toContain("B7");
    expect(rejected.errors.join(" ")).toContain("صيغة");
    expect(rejected.data.product_name).toBeUndefined();
    expect(JSON.stringify(rejected.data)).not.toContain("987654321");

    const formulaInIgnoredColumn = validateCsvRow(rows[1].values, ["item_code", ""], 7, "item_code");
    expect(formulaInIgnoredColumn.status).toBe("rejected");
    expect(formulaInIgnoredColumn.errors.join(" ")).toContain("رقم العمود 2");
  });

  it("rejects formula-driven worksheet headers instead of treating formula markers as source columns", async () => {
    const workbook = '<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Products" sheetId="1" r:id="rId1"/></sheets></workbook>';
    const relationships = '<Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>';
    const worksheet = '<worksheet><sheetData><row r="1"><c r="A1"><f>1+1</f><v>2</v></c></row></sheetData></worksheet>';
    const file = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", worksheet],
    ]);

    await expect(parseXlsxFirstWorksheet(file, () => undefined)).rejects.toThrow("صف العناوين");
  });

  it("rejects an XLSX worksheet when its inflated content does not match the ZIP CRC", async () => {
    const workbook = '<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Products" sheetId="1" r:id="rId1"/></sheets></workbook>';
    const relationships = '<Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>';
    const worksheet = '<worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>item_code</t></is></c></row></sheetData></worksheet>';
    const file = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", worksheet],
    ], "xl/worksheets/sheet1.xml");

    await expect(parseXlsxFirstWorksheet(file, () => undefined)).rejects.toThrow("CRC");
  });

  it("rejects a local ZIP header whose member name differs from the central directory", async () => {
    const workbook = '<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Products" sheetId="1" r:id="rId1"/></sheets></workbook>';
    const relationships = '<Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>';
    const worksheet = '<worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>item_code</t></is></c></row></sheetData></worksheet>';
    const file = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", worksheet],
    ]);
    const buffer = new Uint8Array(await file.arrayBuffer());
    buffer[30] ^= 1;
    const corrupted = new Blob([buffer]);

    await expect(parseXlsxFirstWorksheet(corrupted, () => undefined)).rejects.toThrow("اسم مكون XLSX");
  });


  it("rejects distinct visible sheet names that alias the same worksheet XML member", async () => {
    const workbook = '<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Products" sheetId="1" r:id="rId1"/><sheet name="Products Copy" sheetId="2" r:id="rId2"/></sheets></workbook>';
    const relationships = '<Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>';
    const worksheet = '<worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>item_code</t></is></c></row></sheetData></worksheet>';
    const file = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", worksheet],
    ]);

    await expect(parseXlsxFirstWorksheet(file, () => undefined)).rejects.toThrow("ملف XML نفسه");
  });

  it("rejects an external relationship on a visible sibling sheet before reading the first sheet", async () => {
    const workbook = '<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Products" sheetId="1" r:id="rId1"/><sheet name="External" sheetId="2" r:id="rId2"/></sheets></workbook>';
    const relationships = '<Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="https://example.invalid/sheet2.xml" TargetMode="External"/></Relationships>';
    const worksheet = '<worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>item_code</t></is></c></row></sheetData></worksheet>';
    const file = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", worksheet],
    ]);

    await expect(parseXlsxFirstWorksheet(file, () => undefined)).rejects.toThrow("روابط أوراق XLSX الخارجية");
  });

  it("rejects a visible worksheet relationship when its target XML member is absent", async () => {
    const workbook = '<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Products" sheetId="1" r:id="rId1"/><sheet name="Customers" sheetId="2" r:id="rId2"/></sheets></workbook>';
    const relationships = '<Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/></Relationships>';
    const worksheet = '<worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>item_code</t></is></c></row></sheetData></worksheet>';
    const file = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", worksheet],
    ]);

    await expect(parseXlsxFirstWorksheet(file, () => undefined)).rejects.toThrow("غير موجود داخل المصنف");
  });


  it("rejects duplicate ZIP archive member names before reading worksheet data", async () => {
    const workbook = '<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Products" sheetId="1" r:id="rId1"/></sheets></workbook>';
    const relationships = '<Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>';
    const worksheet = '<worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>item_code</t></is></c></row></sheetData></worksheet>';
    const duplicateMembers = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", worksheet],
      ["xl/worksheets/sheet1.xml", worksheet],
    ]);

    await expect(parseXlsxFirstWorksheet(duplicateMembers, () => undefined))
      .rejects.toThrow("أسماء مسارات مكونات XLSX غير صالحة أو مكررة");
  });


  it("parses bounded shared strings while preserving Arabic values and leading-zero codes", async () => {
    const workbook = '<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Products" sheetId="1" r:id="rId1"/></sheets></workbook>';
    const relationships = '<Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>';
    const sharedStrings = '<sst><si><t>رقم الصنف</t></si><si><t>اسم الصنف</t></si><si><t>000125</t></si><si><t>دقيق فاخر</t></si></sst>';
    const worksheet = '<worksheet><sheetData><row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c></row><row r="2"><c r="A2" t="s"><v>2</v></c><c r="B2" t="s"><v>3</v></c></row></sheetData></worksheet>';
    const file = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/sharedStrings.xml", sharedStrings],
      ["xl/worksheets/sheet1.xml", worksheet],
    ]);
    const rows: string[][] = [];
    await parseXlsxFirstWorksheet(file, (values) => { rows.push(values); });
    expect(rows).toEqual([["رقم الصنف", "اسم الصنف"], ["000125", "دقيق فاخر"]]);
  });


  it("rejects oversized workbook, relationship, and style metadata before materializing XML", async () => {
    const workbook = "<?xml version='1.0'?><workbook xmlns:r='http://schemas.openxmlformats.org/officeDocument/2006/relationships'><sheets><sheet name='Products' sheetId='1' r:id='rId1'/></sheets></workbook>";
    const relationships = "<Relationships><Relationship Id='rId1' Type='http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet' Target='worksheets/sheet1.xml'/></Relationships>";
    const worksheet = "<worksheet><sheetData><row r='1'><c r='A1' t='inlineStr'><is><t>item_code</t></is></c></row></sheetData></worksheet>";

    const oversizedWorkbook = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", worksheet],
    ], undefined, "xl/workbook.xml", 1024 * 1024 + 1);
    await expect(parseXlsxFirstWorksheet(oversizedWorkbook, () => undefined))
      .rejects.toThrow("بيانات تعريف المصنف في XLSX تتجاوز حد الحجم الآمن البالغ 1MB");

    const oversizedRelationships = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/worksheets/sheet1.xml", worksheet],
    ], undefined, "xl/_rels/workbook.xml.rels", 2 * 1024 * 1024 + 1);
    await expect(parseXlsxFirstWorksheet(oversizedRelationships, () => undefined))
      .rejects.toThrow("ملف علاقات XLSX يتجاوز حد الحجم الآمن البالغ 2MB");

    const oversizedStyles = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/styles.xml", "<styleSheet/>"],
      ["xl/worksheets/sheet1.xml", worksheet],
    ], undefined, "xl/styles.xml", 4 * 1024 * 1024 + 1);
    await expect(parseXlsxFirstWorksheet(oversizedStyles, () => undefined))
      .rejects.toThrow("ملف أنماط XLSX يتجاوز حد الحجم الآمن البالغ 4MB");
  });

  it("rejects a shared-string member whose declared inflated size exceeds the 16 MiB cap", async () => {
    const workbook = '<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Products" sheetId="1" r:id="rId1"/></sheets></workbook>';
    const relationships = '<Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>';
    const sharedStrings = '<sst><si><t>small fixture</t></si></sst>';
    const worksheet = '<worksheet><sheetData><row r="1"><c r="A1" t="s"><v>0</v></c></row></sheetData></worksheet>';
    const file = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/sharedStrings.xml", sharedStrings],
      ["xl/worksheets/sheet1.xml", worksheet],
    ], undefined, "xl/sharedStrings.xml");

    await expect(parseXlsxFirstWorksheet(file, () => undefined))
      .rejects.toThrow("يتجاوز حد الحجم الآمن البالغ 16MB");
  });

  it("rejects shared-string tables that exceed the item-count or character-memory budgets", async () => {
    const workbook = '<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Products" sheetId="1" r:id="rId1"/></sheets></workbook>';
    const relationships = '<Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>';
    const worksheet = '<worksheet><sheetData><row r="1"><c r="A1" t="s"><v>0</v></c></row></sheetData></worksheet>';
    const prefix = '<sst>';
    const suffix = '</sst>';

    const tooManyStrings = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/sharedStrings.xml", prefix + "<si><t>x</t></si>".repeat(250_001) + suffix],
      ["xl/worksheets/sheet1.xml", worksheet],
    ]);
    await expect(parseXlsxFirstWorksheet(tooManyStrings, () => undefined))
      .rejects.toThrow("يتجاوز حد 250,000 قيمة");

    const tooManyCharacters = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["xl/sharedStrings.xml", prefix + "<si><t>" + "x".repeat(4_000_001) + "</t></si>" + suffix],
      ["xl/worksheets/sheet1.xml", worksheet],
    ]);
    await expect(parseXlsxFirstWorksheet(tooManyCharacters, () => undefined))
      .rejects.toThrow("يتجاوز حد الذاكرة الآمن");
  });


  it("resolves package-root and normalized relative worksheet targets", async () => {
    const workbook = '<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Products" sheetId="1" r:id="rId1"/></sheets></workbook>';
    const worksheet = '<worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>item_code</t></is></c></row><row r="2"><c r="A2" t="inlineStr"><is><t>1001</t></is></c></row></sheetData></worksheet>';
    for (const target of ["/xl/worksheets/sheet1.xml", "./worksheets/sheet1.xml", "../xl/worksheets/sheet1.xml"]) {
      const relationships = '<Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="' + target + '"/></Relationships>';
      const file = createStoredZip([
        ["xl/workbook.xml", workbook],
        ["xl/_rels/workbook.xml.rels", relationships],
        ["xl/worksheets/sheet1.xml", worksheet],
      ]);
      await expect(parseXlsxFirstWorksheet(file, () => undefined)).resolves.toBeDefined();
    }
  });


  it("rejects relationship targets that escape the XLSX package root", async () => {
    const workbook = '<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Products" sheetId="1" r:id="rId1"/></sheets></workbook>';
    const relationships = '<Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="../../../../outside.xml"/></Relationships>';
    const file = createStoredZip([
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
      ["outside.xml", "<worksheet/>"],
    ]);

    await expect(parseXlsxFirstWorksheet(file, () => undefined)).rejects.toThrow();
  });


  it("rejects worksheet relationship targets with Windows separators or URI syntax", async () => {
    const workbook = '<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Products" sheetId="1" r:id="rId1"/></sheets></workbook>';
    for (const target of ["worksheets\\sheet1.xml", "https://example.invalid/sheet1.xml", "worksheets/sheet1.xml?download=1"]) {
      const relationships = '<Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="' + target + '"/></Relationships>';
      const file = createStoredZip([
        ["xl/workbook.xml", workbook],
        ["xl/_rels/workbook.xml.rels", relationships],
        ["xl/worksheets/sheet1.xml", "<worksheet/>"],
      ]);
      await expect(parseXlsxFirstWorksheet(file, () => undefined)).rejects.toThrow();
    }
  });

  it("rejects a single Windows separator and an actual NUL at the worksheet path boundary", () => {
    expect(resolveXlsxSheetPath("worksheets/sheet1.xml")).toBe("xl/worksheets/sheet1.xml");
    expect(() => resolveXlsxSheetPath("worksheets\\sheet1.xml")).toThrow("مسار ورقة XLSX غير صالح.");
    expect(() => resolveXlsxSheetPath("worksheets/" + String.fromCharCode(0) + "sheet1.xml"))
      .toThrow("مسار ورقة XLSX غير صالح.");
  });

});


describe("XLSX cell type and style integrity", () => {
  const workbook = '<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Products" sheetId="1" r:id="rId1"/></sheets></workbook>';
  const relationships = '<Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>';

  function createWorkbookWithCell(cellXml: string, stylesXml?: string): Blob {
    const entries: Array<[string, string]> = [
      ["xl/workbook.xml", workbook],
      ["xl/_rels/workbook.xml.rels", relationships],
    ];
    if (stylesXml !== undefined) entries.push(["xl/styles.xml", stylesXml]);
    entries.push([
      "xl/worksheets/sheet1.xml",
      '<worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>item_code</t></is></c></row><row r="2">' +
        cellXml + "</row></sheetData></worksheet>",
    ]);
    return createStoredZip(entries);
  }

  it("preserves string cells even when their style is a date format", async () => {
    const styles = '<styleSheet><cellXfs><xf numFmtId="14"/></cellXfs></styleSheet>';
    const file = createWorkbookWithCell('<c r="A2" t="str" s="0"><v>000125</v></c>', styles);
    const rows: string[][] = [];

    await parseXlsxFirstWorksheet(file, (row) => { rows.push(row); });

    expect(rows).toEqual([["item_code"], ["000125"]]);
  });

  it("rejects unsupported cell types instead of interpreting them as numeric cells", async () => {
    const file = createWorkbookWithCell('<c r="A2" t="unexpected"><v>123</v></c>');
    await expect(parseXlsxFirstWorksheet(file, () => undefined))
      .rejects.toThrow("نوع خلية XLSX غير مدعوم");
  });

  it("rejects malformed and out-of-range cell style indexes", async () => {
    const styles = '<styleSheet><cellXfs><xf numFmtId="0"/></cellXfs></styleSheet>';
    for (const styleIndex of ["abc", "-1", "1", "1.5"]) {
      const file = createWorkbookWithCell(
        '<c r="A2" t="n" s="' + styleIndex + '"><v>125</v></c>',
        styles,
      );
      await expect(parseXlsxFirstWorksheet(file, () => undefined))
        .rejects.toThrow("فهرس تنسيق");
    }
  });

  it("rejects malformed, out-of-range, and duplicate number format metadata", async () => {
    const malformedStyles = [
      '<styleSheet><cellXfs><xf numFmtId="not-a-number"/></cellXfs></styleSheet>',
      '<styleSheet><cellXfs><xf numFmtId="65536"/></cellXfs></styleSheet>',
      '<styleSheet><numFmts><numFmt numFmtId="164" formatCode="000000"/><numFmt numFmtId="164" formatCode="0"/></numFmts><cellXfs><xf numFmtId="164"/></cellXfs></styleSheet>',
    ];

    for (const styles of malformedStyles) {
      const file = createWorkbookWithCell('<c r="A2" t="n" s="0"><v>125</v></c>', styles);
      await expect(parseXlsxFirstWorksheet(file, () => undefined))
        .rejects.toThrow("جدول أنماط XLSX");
    }
  });

  it("rejects duplicate style sections and inconsistent declared entry counts", async () => {
    const malformedStyles = [
      '<styleSheet><numFmts count="1"><numFmt numFmtId="164" formatCode="000000"/></numFmts><numFmts count="1"><numFmt numFmtId="165" formatCode="0"/></numFmts><cellXfs><xf numFmtId="164"/></cellXfs></styleSheet>',
      '<styleSheet><numFmts count="2"><numFmt numFmtId="164" formatCode="000000"/></numFmts><cellXfs><xf numFmtId="164"/></cellXfs></styleSheet>',
      '<styleSheet><numFmts><numFmt numFmtId="164" formatCode="000000"/></numFmts><cellXfs count="2"><xf numFmtId="164"/></cellXfs></styleSheet>',
      '<styleSheet><cellXfs><xf numFmtId="164"/></cellXfs><cellXfs><xf numFmtId="164"/></cellXfs></styleSheet>',
      '<styleSheet><numFmts count="invalid"><numFmt numFmtId="164" formatCode="000000"/></numFmts><cellXfs><xf numFmtId="164"/></cellXfs></styleSheet>',
    ];

    for (const styles of malformedStyles) {
      const file = createWorkbookWithCell('<c r="A2" t="n" s="0"><v>125</v></c>', styles);
      await expect(parseXlsxFirstWorksheet(file, () => undefined))
        .rejects.toThrow("جدول أنماط XLSX");
    }
  });

  it("preserves custom zero-padding number formats for numeric item codes", async () => {
    const styles = '<styleSheet><numFmts count="1"><numFmt numFmtId="164" formatCode="000000"/></numFmts><cellXfs count="1"><xf numFmtId="164"/></cellXfs></styleSheet>';
    const file = createWorkbookWithCell('<c r="A2" t="n" s="0"><v>125</v></c>', styles);
    const rows: string[][] = [];

    await parseXlsxFirstWorksheet(file, (row) => { rows.push(row); });

    expect(rows).toEqual([["item_code"], ["000125"]]);
  });

});
