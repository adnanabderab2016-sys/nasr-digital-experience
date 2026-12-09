import { describe, expect, it } from "vitest";
import { detectCsvDialect, StreamingCsvParser } from "@/lib/unified-import";

describe("ERP CSV dialect detection", () => {
  it("detects semicolon separators without being confused by commas inside quoted values", () => {
    const source = 'رقم الصنف;اسم الصنف;ملاحظة\r\n001;أرز;"أبيض، طويل; ممتاز"\r\n002;سكر;"درجة أولى، ناعم"\r\n';
    const dialect = detectCsvDialect(new TextEncoder().encode(source));
    expect(dialect).toEqual({ encoding: "utf-8", delimiter: ";", bomBytes: 0 });
  });

  it("detects tab-separated exports", () => {
    const source = "item_code\tproduct_name\tquantity\r\n001\tRice\t10\r\n002\tSugar\t20\r\n";
    expect(detectCsvDialect(new TextEncoder().encode(source)).delimiter).toBe("\t");
  });

  it("strips and reports UTF-8 and UTF-16 byte-order marks", () => {
    const utf8 = new Uint8Array([0xef, 0xbb, 0xbf, ...new TextEncoder().encode("code;name\n001;Rice")]);
    expect(detectCsvDialect(utf8)).toMatchObject({ encoding: "utf-8", delimiter: ";", bomBytes: 3 });

    const utf16Text = "code;name\r\n001;Rice";
    const utf16Body = new Uint8Array(utf16Text.length * 2);
    for (let index = 0; index < utf16Text.length; index += 1) {
      utf16Body[index * 2] = utf16Text.charCodeAt(index);
      utf16Body[index * 2 + 1] = 0;
    }
    const utf16 = new Uint8Array([0xff, 0xfe, ...utf16Body]);
    expect(detectCsvDialect(utf16)).toMatchObject({ encoding: "utf-16le", delimiter: ";", bomBytes: 2 });
  });

  it("recognizes an Arabic Windows-1256 export when strict UTF-8 decoding fails", () => {
    const bytes = new Uint8Array([0xc7, 0xe1, 0xd5, 0xe4, 0xdd, 0x3b, 0xc7, 0xe1, 0xc7, 0xd3, 0xe3, 0x3b, 0x31, 0x0a]);
    expect(detectCsvDialect(bytes)).toMatchObject({ encoding: "windows-1256", delimiter: ";", bomBytes: 0 });
  });


  it("does not stage Excel's sep directive when delimiter detection already selected that separator", async () => {
    const source = 'sep=;\r\nرقم الصنف;الوصف\r\n001;أرز\r\n';
    const dialect = detectCsvDialect(new TextEncoder().encode(source));
    expect(dialect.delimiter).toBe(";");
    const parser = new StreamingCsvParser(dialect.delimiter);
    const rows: string[][] = [];
    await parser.push(source, (row) => { rows.push(row); }, true);
    expect(rows).toEqual([
      ["رقم الصنف", "الوصف"],
      ["001", "أرز"],
    ]);
  });

  it("honors Excel's sep directive and parses the following rows with the declared delimiter", async () => {
    const parser = new StreamingCsvParser(",");
    const rows: string[][] = [];
    await parser.push('sep=;\r\nرقم الصنف;الوصف\r\n001;"قيمة فيها , وفاصلة منقوطة ;"\r\n', (row) => { rows.push(row); }, true);
    expect(rows).toEqual([
      ["رقم الصنف", "الوصف"],
      ["001", "قيمة فيها , وفاصلة منقوطة ;"],
    ]);
  });


  it("rejects quote characters embedded in unquoted fields instead of rewriting the value", async () => {
    const parser = new StreamingCsvParser(";");
    await expect(parser.push('code;note\n001;before"after\n', () => undefined, true))
      .rejects.toThrow("علامة اقتباس في منتصف خلية غير مقتبسة");
  });

  it("rejects text appended after a closing quote, including across chunk boundaries", async () => {
    const parser = new StreamingCsvParser(";");
    const rows: string[][] = [];
    await parser.push('code;note\n001;"quoted"', (row) => { rows.push(row); });
    await expect(parser.push("suffix\n", (row) => { rows.push(row); }, true))
      .rejects.toThrow("أحرف بعد إغلاق علامة الاقتباس");
    expect(rows).toEqual([["code", "note"]]);
  });

  it("allows quoted empty cells and exact RFC4180 closing boundaries", async () => {
    const parser = new StreamingCsvParser(";");
    const rows: string[][] = [];
    await parser.push('code;note\n001;""\n002;"valid"\n', (row) => { rows.push(row); }, true);
    expect(rows).toEqual([["code", "note"], ["001", ""], ["002", "valid"]]);
  });

  it("preserves quoted newlines and escaped quotes when a chunk splits a field", async () => {
    const parser = new StreamingCsvParser(";");
    const rows: string[][] = [];
    await parser.push('code;note\r\n001;"first line\r\nsecond ', (row) => { rows.push(row); });
    await parser.push('line with ""quote"""\r\n002;done', (row) => { rows.push(row); }, true);
    expect(rows).toEqual([
      ["code", "note"],
      ["001", 'first line\r\nsecond line with "quote"'],
      ["002", "done"],
    ]);
  });
});
