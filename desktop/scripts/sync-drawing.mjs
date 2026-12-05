import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const srcDir = path.resolve(root, "..", "Sources", "TildeUI", "DrawingWeb");
const dstDir = path.resolve(root, "public", "drawing");

fs.mkdirSync(dstDir, { recursive: true });
for (const file of ["draw.js", "draw.css", "draw.html"]) {
  fs.copyFileSync(path.join(srcDir, file), path.join(dstDir, file));
}
