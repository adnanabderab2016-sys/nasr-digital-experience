import { describe, expect, it } from "vitest";
import { assertImportFileSignature } from "./unified-import";

const ZIP = new Uint8Array([0x50, 0x4b, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00]);
const LEGACY_XLS = new Uint8Array([0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1]);
const PDF = new TextEncoder().encode("%PDF-1.7");
const CSV = new TextEncoder().encode("item_code,product_name\n1001,سكر");
const UTF8_BOM_CSV = new Uint8Array([0xef, 0xbb, 0xbf, ...CSV]);
const UTF16LE_CSV = new Uint8Array([0xff, 0xfe, 0x69, 0x00, 0x64, 0x00]);

describe("import source file signature", () => {
  it("accepts a ZIP-based XLSX signature and rejects renamed text/PDF/OLE files", () => {
    expect(() => assertImportFileSignature("xlsx", ZIP)).not.toThrow();
    expect(() => assertImportFileSignature("xlsx", CSV)).toThrow(/توقيعه الداخلي/);
    expect(() => assertImportFileSignature("xlsx", LEGACY_XLS)).toThrow(/XLS ثنائي/);
    expect(() => assertImportFileSignature("xlsx", PDF)).toThrow(/PDF/);
  });

  it("accepts UTF-8 and UTF-16 CSV prefixes while rejecting renamed binary formats", () => {
    expect(() => assertImportFileSignature("csv", CSV)).not.toThrow();
    expect(() => assertImportFileSignature("csv", UTF8_BOM_CSV)).not.toThrow();
    expect(() => assertImportFileSignature("csv", UTF16LE_CSV)).not.toThrow();
    expect(() => assertImportFileSignature("csv", ZIP)).toThrow(/XLSX\/ZIP/);
    expect(() => assertImportFileSignature("csv", LEGACY_XLS)).toThrow(/XLS ثنائي/);
    expect(() => assertImportFileSignature("csv", PDF)).toThrow(/PDF/);
  });

  it("fails closed when an XLSX file is too short to carry the required ZIP local header", () => {
    expect(() => assertImportFileSignature("xlsx", new Uint8Array([0x50, 0x4b, 0x03]))).toThrow(/توقيعه الداخلي/);
  });
});
