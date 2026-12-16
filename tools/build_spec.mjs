// Prints docs/spec/seam-spec.html to docs/spec/seam-spec.pdf with headless Chrome or Edge.
// tools/spec (seam run tools/spec/main.sm) writes the HTML and then runs this script.

import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { fileURLToPath, pathToFileURL } from "node:url";

const rootDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const htmlPath = path.join(rootDir, "docs", "spec", "seam-spec.html");
const pdfPath = path.join(rootDir, "docs", "spec", "seam-spec.pdf");

function findBrowser() {
    const candidates = [
        "C:\\Program Files (x86)\\Google\\Chrome\\Application\\chrome.exe",
        "C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe",
        "C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe",
        "C:\\Program Files\\Microsoft\\Edge\\Application\\msedge.exe",
        "/usr/bin/google-chrome",
        "/usr/bin/chromium",
        "/usr/bin/chromium-browser"
    ];
    for (const c of candidates) {
        if (fs.existsSync(c)) return c;
    }
    return null;
}

if (!fs.existsSync(htmlPath)) {
    console.error(`error: ${htmlPath} does not exist; run tools/spec first`);
    process.exit(1);
}

const browser = findBrowser();
if (!browser) {
    console.error("error: no Chrome or Edge binary found to render PDF");
    process.exit(1);
}

execFileSync(browser, [
    "--headless=new",
    "--disable-gpu",
    "--no-pdf-header-footer",
    `--print-to-pdf=${pdfPath}`,
    pathToFileURL(htmlPath).href
], { stdio: "inherit" });
console.log(`wrote ${pdfPath}`);
