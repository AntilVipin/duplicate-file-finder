"use strict";
/* Tests for Duplicate File Finder. Run: node test.js
   Covers the HTML tool's core (extracted from src.html) and the Mac
   DuplicateFinder.command scanner (run against a temp fixture folder). */
const fs = require("fs"), os = require("os"), path = require("path"),
      crypto = require("crypto"), assert = require("assert"),
      { execFileSync } = require("child_process");
const here = __dirname;

/* --- extract core from src.html --- */
const html = fs.readFileSync(path.join(here, "src.html"), "utf8");
assert(!/https?:\/\//.test(html), "src.html must make zero network requests");
assert(!/<script[^>]+src=|<link[^>]+href=/.test(html), "no external scripts/styles");
const core = html.split("/*CORE-START*/")[1].split("/*CORE-END*/")[0];
const mod = { exports: {} };
new Function("module", "exports", core)(mod, mod.exports);
const { Sha256, findDuplicateGroups, pickKeep, isHiddenPath } = mod.exports;

/* --- SHA-256 vectors, incl. awkward chunk boundaries --- */
function shaOf(buf, chunk) {
  const h = new Sha256();
  for (let i = 0; i < buf.length; i += chunk) h.update(buf.subarray(i, i + chunk));
  if (!buf.length) h.update(new Uint8Array(0));
  return h.hex();
}
assert.strictEqual(shaOf(Buffer.from(""), 1),
  "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
assert.strictEqual(shaOf(Buffer.from("abc"), 2),
  "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
const big = crypto.randomBytes(300000);
for (const chunk of [1, 63, 64, 65, 1000, 65536, 1048576]) {
  assert.strictEqual(shaOf(big, chunk),
    crypto.createHash("sha256").update(big).digest("hex"), "chunk " + chunk);
}
assert(isHiddenPath("Folder/.git/config") && isHiddenPath("Folder/.DS_Store"));
assert(!isHiddenPath("Folder/sub/file.txt"));

/* --- grouping logic on fake File-like objects --- */
function fake(p, content, mtime) {
  const buf = Buffer.isBuffer(content) ? content : Buffer.from(content);
  return { name: path.basename(p), path: p, size: buf.length, lastModified: mtime || 0,
    slice: (a, b) => ({ arrayBuffer: async () =>
      buf.buffer.slice(buf.byteOffset + a, buf.byteOffset + b) }) };
}
(async () => {
  const bigContent = crypto.randomBytes(500000);           // > sample threshold
  const bigAltered = Buffer.from(bigContent); bigAltered[250000] ^= 1; // same size, diff middle
  const files = [
    fake("Docs/report.pdf", "same-content", 1000),
    fake("Docs/copy of report.pdf", "same-content", 2000),
    fake("Backup/report.pdf", "same-content", 500),
    fake("Docs/unique.txt", "unique"),
    fake("Docs/samesize-a.bin", "AAAA"),
    fake("Docs/samesize-b.bin", "BBBB"),                    // same size, diff content
    fake("Media/movie.mp4", bigContent, 100),
    fake("Media/movie (1).mp4", bigContent, 200),
    fake("Media/movie-edited.mp4", bigAltered, 300),        // sample stage must reject
    fake("Docs/.hidden-dup", "same-content", 1),
    fake("Docs/empty1", ""), fake("Docs/empty2", ""),
  ];
  const res = await findDuplicateGroups(files,
    { ignoreHidden: true, ignoreEmpty: true, minSize: 0 }, null, null);
  assert.strictEqual(res.groups.length, 2, "expected 2 groups, got " + res.groups.length);
  const bySize = Object.fromEntries(res.groups.map(g => [g.size, g]));
  assert.strictEqual(bySize[12].files.length, 3);
  assert.strictEqual(bySize[500000].files.length, 2);
  assert.strictEqual(res.groups[0].wasted, 500000, "sorted by reclaimable space");
  assert.strictEqual(pickKeep(bySize[12].files, "oldest").path, "Backup/report.pdf");
  assert.strictEqual(pickKeep(bySize[12].files, "alpha").path, "Backup/report.pdf");
  assert.strictEqual(pickKeep(bySize[12].files, "shortest").path, "Docs/report.pdf");

  /* min-size filter + cancellation */
  const res2 = await findDuplicateGroups(files,
    { ignoreHidden: true, ignoreEmpty: true, minSize: 100000 }, null, null);
  assert.strictEqual(res2.groups.length, 1);
  await assert.rejects(findDuplicateGroups(files, {}, null, { cancelled: true }),
    /cancelled/);
  console.log("HTML core: OK");

  /* --- Mac scanner end to end --- */
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "dupfinder-test-"));
  const root = path.join(tmp, "My Folder"), out = path.join(tmp, "out");
  fs.mkdirSync(path.join(root, "sub"), { recursive: true });
  fs.mkdirSync(path.join(root, ".hidden"), { recursive: true });
  fs.writeFileSync(path.join(root, "photo.jpg"), bigContent);
  fs.writeFileSync(path.join(root, "sub", "photo copy.jpg"), bigContent);
  fs.writeFileSync(path.join(root, "sub", "photo-edited.jpg"), bigAltered);
  fs.writeFileSync(path.join(root, "notes.txt"), "hello duplicates");
  fs.writeFileSync(path.join(root, "sub", "notes, copy.txt"), "hello duplicates");
  fs.writeFileSync(path.join(root, ".hidden", "notes.txt"), "hello duplicates");
  fs.writeFileSync(path.join(root, "empty"), "");
  const old = new Date("2020-01-01"), newer = new Date("2024-01-01");
  fs.utimesSync(path.join(root, "photo.jpg"), old, old);
  fs.utimesSync(path.join(root, "sub", "photo copy.jpg"), newer, newer);

  const stdout = execFileSync("perl",
    [path.join(here, "DuplicateFinder.command"),
     "--folder", root, "--out", out, "--no-open"], { encoding: "utf8" });
  assert(/2 duplicate groups, 2 extra copies/.test(stdout), stdout);
  const csv = fs.readFileSync(path.join(out, "duplicates.csv"), "utf8");
  assert(csv.includes('"') && csv.includes("notes, copy.txt"), "CSV quoting: " + csv);
  assert(!csv.includes(".hidden"), "hidden files ignored");
  assert(!csv.includes("photo-edited"), "same-size different content not flagged");
  const keepLine = csv.split("\n").find(l => l.includes("photo.jpg") && l.includes(",keep,"));
  assert(keepLine && keepLine.includes(path.join(root, "photo.jpg")),
    "oldest copy is KEEP with full path: " + csv);
  const report = fs.readFileSync(path.join(out, "report.html"), "utf8");
  assert(report.includes("DUPLICATE") && report.includes(esc(root)), "report has full paths");
  function esc(s) { return s.replace(/&/g, "&amp;"); }
  fs.rmSync(tmp, { recursive: true, force: true });
  console.log("Mac scanner: OK");
  console.log("All tests passed.");
})().catch(e => { console.error(e); process.exit(1); });
