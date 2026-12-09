// Generates docs/spec/seam-spec.html and docs/spec/seam-spec.pdf from docs/spec/seam-spec.md.
// Zero external dependencies; uses headless Chrome/Edge for PDF output.

import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { fileURLToPath, pathToFileURL } from "node:url";

const rootDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const mdPath = path.join(rootDir, "docs", "spec", "seam-spec.md");
const htmlPath = path.join(rootDir, "docs", "spec", "seam-spec.html");
const pdfPath = path.join(rootDir, "docs", "spec", "seam-spec.pdf");

function escapeHtml(s) {
    return s
        .replace(/&/g, "&amp;")
        .replace(/</g, "&lt;")
        .replace(/>/g, "&gt;")
        .replace(/"/g, "&quot;");
}

function slugify(text) {
    return text
        .toLowerCase()
        .replace(/`([^`]+)`/g, "$1")
        .replace(/[^a-z0-9]+/g, "-")
        .replace(/^-+|-+$/g, "");
}

function highlightSeam(code) {
    const keywords = new Set([
        "struct", "union", "enum", "enum_flags", "if", "else", "ifx", "then",
        "for", "case", "switch", "return", "defer", "errdefer", "break",
        "continue", "cast", "xx", "using", "push_context", "operator",
        "or_return", "or_else", "or_break", "true", "false", "null"
    ]);
    const types = new Set([
        "s8", "s16", "s32", "s64", "u8", "u16", "u32", "u64", "int",
        "f32", "f64", "float", "bool", "string", "void", "Any", "Type",
        "Code", "TypedCode", "Context", "Allocator", "TypeInfo"
    ]);
    const tokenRe = /(\/\/[^\n]*|\/\*[\s\S]*?\*\/|"(?:\\.|[^"\\])*"|#[a-zA-Z_][a-zA-Z0-9_]*|@[a-zA-Z_][a-zA-Z0-9_]*|\b0[xXbBoO][0-9a-fA-F_]+\b|\b\d[\d_]*(?:\.\d[\d_]*)?(?:[eE][+-]?\d+)?\b|\b[a-zA-Z_][a-zA-Z0-9_]*\b)/g;
    let out = "";
    let last = 0;
    for (const m of code.matchAll(tokenRe)) {
        out += escapeHtml(code.slice(last, m.index));
        const tok = m[0];
        if (tok.startsWith("//") || tok.startsWith("/*")) {
            out += `<span class="tok-comment">${escapeHtml(tok)}</span>`;
        } else if (tok.startsWith('"')) {
            out += `<span class="tok-string">${escapeHtml(tok)}</span>`;
        } else if (tok.startsWith("#")) {
            out += `<span class="tok-dir">${escapeHtml(tok)}</span>`;
        } else if (tok.startsWith("@")) {
            out += `<span class="tok-note">${escapeHtml(tok)}</span>`;
        } else if (/^\d/.test(tok)) {
            out += `<span class="tok-num">${escapeHtml(tok)}</span>`;
        } else if (keywords.has(tok)) {
            out += `<span class="tok-kw">${escapeHtml(tok)}</span>`;
        } else if (types.has(tok)) {
            out += `<span class="tok-type">${escapeHtml(tok)}</span>`;
        } else {
            out += escapeHtml(tok);
        }
        last = m.index + tok.length;
    }
    out += escapeHtml(code.slice(last));
    return out;
}

function renderInline(text) {
    // Split on inline code spans first so formatting inside code is untouched.
    const parts = text.split(/(``[^`]+``|`[^`]+`)/g);
    return parts.map((part, idx) => {
        if (idx % 2 === 1) {
            const inner = part.startsWith("``") ? part.slice(2, -2).trim() : part.slice(1, -1);
            return `<code>${escapeHtml(inner)}</code>`;
        }
        let s = escapeHtml(part);
        s = s.replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>");
        s = s.replace(/\*([^*]+)\*/g, "<em>$1</em>");
        return s;
    }).join("");
}

function splitTableRow(line) {
    const trimmed = line.trim().replace(/^\|/, "").replace(/\|$/, "");
    const cells = [];
    let cur = "";
    for (let i = 0; i < trimmed.length; i++) {
        if (trimmed[i] === "\\" && trimmed[i + 1] === "|") {
            cur += "|";
            i++;
        } else if (trimmed[i] === "|") {
            cells.push(cur.trim());
            cur = "";
        } else {
            cur += trimmed[i];
        }
    }
    cells.push(cur.trim());
    return cells;
}

function parseMarkdown(md) {
    const lines = md.replace(/\r\n/g, "\n").split("\n");
    const toc = [];
    const html = [];
    let i = 0;

    while (i < lines.length) {
        const line = lines[i];

        if (line.trim() === "") {
            i++;
            continue;
        }

        // Fenced code block.
        const fence = line.match(/^```(\w*)\s*$/);
        if (fence) {
            const lang = fence[1];
            const codeLines = [];
            i++;
            while (i < lines.length && !lines[i].startsWith("```")) {
                codeLines.push(lines[i]);
                i++;
            }
            i++;
            const raw = codeLines.join("\n");
            const body = lang === "seam" ? highlightSeam(raw) : escapeHtml(raw);
            html.push(`<pre class="code-block"><code>${body}</code></pre>`);
            continue;
        }

        // Headings.
        const heading = line.match(/^(#{1,4})\s+(.*)$/);
        if (heading) {
            const level = heading[1].length;
            const text = heading[2].trim();
            const id = slugify(text);
            if (level === 2 || level === 3) {
                toc.push({ level, text, id });
            }
            html.push(`<h${level} id="${id}">${renderInline(text)}</h${level}>`);
            i++;
            continue;
        }

        // Tables.
        if (line.trim().startsWith("|") && i + 1 < lines.length && /^\|[\s:-]+\|/.test(lines[i + 1].trim())) {
            const headers = splitTableRow(line);
            i += 2;
            const rows = [];
            while (i < lines.length && lines[i].trim().startsWith("|")) {
                rows.push(splitTableRow(lines[i]));
                i++;
            }
            let t = "<table><thead><tr>";
            for (const h of headers) t += `<th>${renderInline(h)}</th>`;
            t += "</tr></thead><tbody>";
            for (const r of rows) {
                t += "<tr>";
                for (const c of r) t += `<td>${renderInline(c)}</td>`;
                t += "</tr>";
            }
            t += "</tbody></table>";
            html.push(t);
            continue;
        }

        // Unordered list.
        if (/^- /.test(line)) {
            let list = "<ul>";
            while (i < lines.length && /^- /.test(lines[i])) {
                list += `<li>${renderInline(lines[i].slice(2).trim())}</li>`;
                i++;
            }
            list += "</ul>";
            html.push(list);
            continue;
        }

        // Ordered list.
        if (/^\d+\.\s+/.test(line)) {
            let list = "<ol>";
            while (i < lines.length && /^\d+\.\s+/.test(lines[i])) {
                list += `<li>${renderInline(lines[i].replace(/^\d+\.\s+/, "").trim())}</li>`;
                i++;
            }
            list += "</ol>";
            html.push(list);
            continue;
        }

        // Paragraph.
        const para = [];
        while (
            i < lines.length &&
            lines[i].trim() !== "" &&
            !/^#{1,4}\s+/.test(lines[i]) &&
            !lines[i].startsWith("```") &&
            !lines[i].trim().startsWith("|") &&
            !/^- /.test(lines[i]) &&
            !/^\d+\.\s+/.test(lines[i])
        ) {
            para.push(lines[i].trim());
            i++;
        }
        html.push(`<p>${renderInline(para.join(" "))}</p>`);
    }

    return { body: html.join("\n"), toc };
}

function buildHtml(md) {
    const { body, toc } = parseMarkdown(md);
    const tocHtml = toc
        .map((item) => `<li class="toc-l${item.level}"><a href="#${item.id}">${renderInline(item.text)}</a></li>`)
        .join("\n");

    return `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Seam Language Specification</title>
<style>
  :root {
    --bg: #ffffff;
    --fg: #1a1d21;
    --muted: #59636e;
    --border: #d8dee4;
    --code-bg: #f6f8fa;
    --accent: #0969da;
  }
  * { box-sizing: border-box; }
  body {
    margin: 0;
    font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif;
    font-size: 15px;
    line-height: 1.6;
    color: var(--fg);
    background: var(--bg);
    display: flex;
  }
  nav.toc {
    width: 270px;
    flex-shrink: 0;
    position: sticky;
    top: 0;
    height: 100vh;
    overflow-y: auto;
    padding: 24px 18px;
    border-right: 1px solid var(--border);
    background: #fafbfc;
    font-size: 13px;
  }
  nav.toc h2 {
    margin: 0 0 12px;
    font-size: 12px;
    text-transform: uppercase;
    letter-spacing: 0.06em;
    color: var(--muted);
    border: none;
    padding: 0;
  }
  nav.toc ul { list-style: none; padding: 0; margin: 0; }
  nav.toc li { margin: 4px 0; }
  nav.toc li.toc-l3 { padding-left: 14px; font-size: 12px; }
  nav.toc a { color: var(--fg); text-decoration: none; }
  nav.toc a:hover { color: var(--accent); text-decoration: underline; }
  main {
    max-width: 860px;
    padding: 36px 48px 64px;
    flex: 1;
    min-width: 0;
  }
  h1 { font-size: 28px; margin-top: 0; border-bottom: 2px solid var(--fg); padding-bottom: 8px; }
  h2 { font-size: 20px; margin-top: 32px; border-bottom: 1px solid var(--border); padding-bottom: 4px; page-break-after: avoid; }
  h3 { font-size: 16px; margin-top: 22px; page-break-after: avoid; }
  h4 { font-size: 14.5px; margin-top: 16px; color: var(--muted); page-break-after: avoid; }
  p { margin: 10px 0; }
  ul, ol { margin: 10px 0; padding-left: 24px; }
  li { margin: 4px 0; }
  code {
    font-family: "Cascadia Code", "JetBrains Mono", Consolas, monospace;
    font-size: 0.88em;
    background: var(--code-bg);
    padding: 1px 4px;
    border-radius: 3px;
  }
  pre.code-block {
    background: var(--code-bg);
    border: 1px solid var(--border);
    border-radius: 5px;
    padding: 12px 14px;
    overflow-x: auto;
    line-height: 1.45;
    page-break-inside: avoid;
  }
  pre.code-block code { background: none; padding: 0; font-size: 13px; }
  table {
    width: 100%;
    border-collapse: collapse;
    margin: 14px 0;
    font-size: 13.5px;
    page-break-inside: auto;
  }
  tr { page-break-inside: avoid; }
  th, td {
    border: 1px solid var(--border);
    padding: 6px 10px;
    text-align: left;
    vertical-align: top;
  }
  th { background: var(--code-bg); font-weight: 600; }
  .tok-kw { color: #cf222e; font-weight: 600; }
  .tok-type { color: #0550ae; }
  .tok-dir { color: #8250df; }
  .tok-note { color: #953800; }
  .tok-string { color: #0a3069; }
  .tok-num { color: #116329; }
  .tok-comment { color: #6e7781; font-style: italic; }

  @page {
    size: A4;
    margin: 18mm 16mm 18mm 16mm;
  }
  @media print {
    body { display: block; font-size: 10.5pt; }
    nav.toc { display: none; }
    main { max-width: none; padding: 0; }
    pre.code-block { white-space: pre-wrap; word-break: break-word; }
  }
</style>
</head>
<body>
<nav class="toc">
  <h2>Contents</h2>
  <ul>
${tocHtml}
  </ul>
</nav>
<main>
${body}
</main>
</body>
</html>
`;
}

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

const md = fs.readFileSync(mdPath, "utf8");
const html = buildHtml(md);
fs.writeFileSync(htmlPath, html, "utf8");
console.log(`wrote ${htmlPath}`);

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
