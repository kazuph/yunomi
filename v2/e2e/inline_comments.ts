import { spawn, type ChildProcess } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { chromium, type Browser, type Page } from "playwright";

const SERVER_JS = new URL("../_build/js/release/build/server/server.js", import.meta.url).pathname;
const WORK_DIR = mkdtempSync(join(tmpdir(), "yunomi-inline-comments-"));
const LOCK_DIR = join(WORK_DIR, "locks");
const REVIEW_DIR = join(WORK_DIR, "reviews");
const SAMPLE = join(WORK_DIR, "project-alpha", "docs", "inline-comments.md");
const BASE_PORT = 5887;
const EVIDENCE_DIR = process.env.YUNOMI_INLINE_EVIDENCE_DIR || "";

mkdirSync(LOCK_DIR, { recursive: true });
mkdirSync(REVIEW_DIR, { recursive: true });
mkdirSync(join(WORK_DIR, "project-alpha", "docs"), { recursive: true });
mkdirSync(join(WORK_DIR, "project-alpha", ".git"), { recursive: true });
if (EVIDENCE_DIR) mkdirSync(EVIDENCE_DIR, { recursive: true });
writeFileSync(SAMPLE, [
  "# Heading", "", "Paragraph with ![image](cat.png) and ![video](clip.mp4).", "",
  "- list item", "  - nested item", "", "1. ordered item", "2. second ordered item", "", "> quoted block", "", "---", "",
  "```ts", "const answer = 42;", "```", "", "| Name | Value |", "|---|---|", "| alpha | **one** |", "",
  "```mermaid", "flowchart LR", "  A --> B", "```", "", "<details>", "<summary>More</summary>", "",
  "Inside details", "</details>", "", '<div class="raw-note">Raw HTML</div>',
].join("\n"));

let failures = 0;
function assert(condition: boolean, message: string, detail?: unknown): void {
  if (condition) console.log(`PASS: ${message}`);
  else { failures++; console.error(`FAIL: ${message}`); if (detail !== undefined) console.error(JSON.stringify(detail, null, 2)); }
}

function startServer(): Promise<{ proc: ChildProcess; port: number; output: () => string }> {
  return new Promise((resolve, reject) => {
    const proc = spawn(process.execPath, [SERVER_JS, "--no-open", "--port", String(BASE_PORT), SAMPLE], {
      cwd: new URL("..", import.meta.url).pathname,
      env: { ...process.env, HERDR_PANE_ID: "", YUNOMI_NOTIFY_CMD: "", YUNOMI_LOCK_DIR: LOCK_DIR, YUNOMI_REVIEW_DIR: REVIEW_DIR },
      stdio: ["ignore", "pipe", "pipe"],
    });
    let output = "";
    let settled = false;
    const consume = (chunk: Buffer) => {
      output += chunk.toString("utf8");
      const match = output.match(/http:\/\/127\.0\.0\.1:(\d+)/);
      if (!settled && match) { settled = true; resolve({ proc, port: Number(match[1]), output: () => output }); }
    };
    proc.stdout?.on("data", consume); proc.stderr?.on("data", consume);
    proc.on("exit", (code) => { if (!settled) reject(new Error(`server exited before ready (${code})\n${output}`)); });
    setTimeout(() => { if (!settled) reject(new Error(`server startup timeout\n${output}`)); }, 15_000);
  });
}

async function stopServer(proc: ChildProcess): Promise<void> {
  if (proc.exitCode !== null) return;
  await new Promise<void>((resolve) => { proc.once("exit", () => resolve()); proc.kill("SIGTERM"); setTimeout(resolve, 2_000); });
}

function commentTexts(page: Page, text: string, root = "") {
  const scope = root ? page.locator(root) : page;
  return scope.locator(".yunomi-inline-comment-text").filter({ hasText: text });
}

async function clickElement(page: Page, selector: string): Promise<void> {
  await page.locator(selector).first().evaluate((element) => {
    const media = element.matches("img:not(.timeline-thumb),video.video-preview,.mermaid-container");
    const host = element.matches("video.video-preview")
      ? element.closest(".video-overlay-wrapper")
      : element.matches("img:not(.timeline-thumb)")
        ? element.parentElement
        : element;
    const sourceHost = element.closest("[data-source-line],[data-source-start-line]");
    const button = media
      ? host?.querySelector(":scope > .yunomi-comment-button")
        || sourceHost?.querySelector(":scope > .yunomi-comment-button")
      : null;
    const clickable = button || element;
    (clickable as HTMLElement).click();
  });
  await page.waitForSelector(".yunomi-inline-comment-editor #comment-input", { state: "visible" });
}

async function layoutOverlaps(page: Page): Promise<Array<{ first: string; second: string; area: number }>> {
  return page.evaluate(() => {
    const selector = [
      "#md-preview h1", "#md-preview h2", "#md-preview h3", "#md-preview h4", "#md-preview h5", "#md-preview h6",
      "#md-preview p", "#md-preview li", "#md-preview ol", "#md-preview ul", "#md-preview td", "#md-preview th",
      "#md-preview pre", "#md-preview blockquote", "#md-preview hr", "#md-preview img:not(.timeline-thumb)",
      "#md-preview video.video-preview", "#md-preview .mermaid-container", "#md-preview details",
      "#md-preview .markdown-html-block", "#md-preview .yunomi-inline-comment-editor",
    ].join(",");
    const elements = Array.from(new Set(document.querySelectorAll<HTMLElement>(selector))).filter((element) => {
      const rect = element.getBoundingClientRect();
      const style = getComputedStyle(element);
      return style.display !== "none" && style.visibility !== "hidden" && rect.width > 0 && rect.height > 0;
    });
    const overlaps: Array<{ first: string; second: string; area: number }> = [];
    for (let firstIndex = 0; firstIndex < elements.length; firstIndex++) {
      for (let secondIndex = firstIndex + 1; secondIndex < elements.length; secondIndex++) {
        const first = elements[firstIndex];
        const second = elements[secondIndex];
        if (first.contains(second) || second.contains(first)) continue;
        const a = first.getBoundingClientRect();
        const b = second.getBoundingClientRect();
        const width = Math.max(0, Math.min(a.right, b.right) - Math.max(a.left, b.left));
        const height = Math.max(0, Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top));
        if (width * height > 0) overlaps.push({
          first: `${first.tagName.toLowerCase()}.${first.className}`,
          second: `${second.tagName.toLowerCase()}.${second.className}`,
          area: width * height,
        });
      }
    }
    return overlaps;
  });
}

async function exerciseType(page: Page, name: string, selector: string): Promise<void> {
  await clickElement(page, selector);
  if (name === "image") {
    const editorPlacement = await page.evaluate(() => {
      const editor = document.querySelector<HTMLElement>(".yunomi-inline-comment-editor");
      return { parent: editor?.parentElement?.tagName || "", previous: editor?.previousElementSibling?.tagName || "" };
    });
    assert(editorPlacement.parent !== "P" && editorPlacement.previous === "P", "image editor is one valid sibling after its nearest block", editorPlacement);
  }
  if (name === "heading") {
    const placement = await page.evaluate(() => {
      const heading = document.querySelector<HTMLElement>("#md-preview h1.md-heading-toggle");
      const content = heading?.closest("details.heading-toggle")?.querySelector<HTMLElement>(":scope > .toggle-content");
      const editor = content?.querySelector<HTMLElement>(":scope > .yunomi-inline-comment-editor");
      if (!heading || !content || !editor) return null;
      const headingRect = heading.getBoundingClientRect();
      const contentRect = content.getBoundingClientRect();
      const editorRect = editor.getBoundingClientRect();
      const reservedWidth = parseFloat(getComputedStyle(editor).marginRight);
      const borderLeft = parseFloat(getComputedStyle(editor).borderLeftWidth);
      const borderRight = parseFloat(getComputedStyle(editor).borderRightWidth);
      return { headingBottom: headingRect.bottom, editorTop: editorRect.top, editorWidth: editorRect.width, contentWidth: contentRect.width, reservedWidth, borderLeft, borderRight };
    });
    assert(
      placement !== null
        && placement.editorTop >= placement.headingBottom
        && Math.abs(placement.borderLeft - placement.borderRight) <= 0.5
        && placement.borderLeft <= 1.5,
      "heading editor renders below the heading as a matching comment card without a left accent bar",
      placement,
    );
    const overlaps = await layoutOverlaps(page);
    assert(overlaps.length === 0, "opening an editor does not overlap any rendered block element", overlaps);
  }
  if (EVIDENCE_DIR && name === "heading") {
    await page.screenshot({ path: join(EVIDENCE_DIR, "01-inline-editor-under-heading.png"), fullPage: true });
  }
  const source = `created ${name}`;
  const initial = name === "paragraph" ? "**bold** and `code`" : source;
  const visible = name === "paragraph" ? "bold and code" : source;
  await page.locator(".yunomi-inline-comment-editor #comment-input").fill(initial);
  await page.locator(".yunomi-inline-comment-editor #save-comment").click();
  await page.waitForFunction((text) => Array.from(document.querySelectorAll(".yunomi-inline-comment-text")).some((node) => (node.textContent || "").trim() === text), visible, { timeout: 5_000 }).catch(async (error) => {
    throw new Error(`${name}: saved inline comment did not render; editor=${await page.locator(".yunomi-inline-comment-editor").count()} comments=${await page.locator(".yunomi-inline-comment-text").allTextContents()}\n${error}`);
  });
  const surfaces = await commentTexts(page, visible).count();
  assert(surfaces === 1, `${name}: saved comment has one canonical inline view`, { surfaces });
  if (name === "paragraph") {
    const rendered = await page.locator(".yunomi-inline-comment-text").evaluate((node) => {
      const holder = node.closest<HTMLElement>(".yunomi-inline-comment");
      const style = holder ? getComputedStyle(holder) : null;
      return {
        strong: node.querySelectorAll("strong").length,
        code: node.querySelectorAll("code").length,
        html: node.innerHTML,
        borderLeft: style ? parseFloat(style.borderLeftWidth) : -1,
        borderRight: style ? parseFloat(style.borderRightWidth) : -1,
        padTop: style ? parseFloat(style.paddingTop) : -1,
        padRight: style ? parseFloat(style.paddingRight) : -1,
        padBottom: style ? parseFloat(style.paddingBottom) : -1,
        padLeft: style ? parseFloat(style.paddingLeft) : -1,
        bubbleGap: (() => {
          const bubble = node.getBoundingClientRect();
          const card = holder?.getBoundingClientRect();
          if (!card) return null;
          return {
            top: bubble.top - card.top,
            right: card.right - bubble.right,
            bottom: card.bottom - bubble.bottom,
            left: bubble.left - card.left,
          };
        })(),
      };
    });
    assert(
      rendered.strong === 1 &&
        rendered.code === 1 &&
        Math.abs(rendered.borderLeft - rendered.borderRight) <= 0.5 &&
        rendered.borderLeft <= 1.5,
      "pending paragraph comments render markdown in a card without a left accent bar",
      rendered,
    );
    assert(
      rendered.padTop >= 10 &&
        rendered.padRight >= 12 &&
        rendered.padBottom >= 10 &&
        rendered.padLeft >= 12 &&
        (rendered.bubbleGap?.bottom ?? 0) >= 10 &&
        (rendered.bubbleGap?.right ?? 0) >= 12 &&
        (rendered.bubbleGap?.left ?? 0) >= 24,
      "pending comment cards keep inset around the header and bubble",
      rendered,
    );
  }
  if (name === "image") {
    const savedPlacement = await commentTexts(page, visible).evaluate((text) => {
      const holder = text.closest<HTMLElement>(".yunomi-inline-comment");
      return { parent: holder?.parentElement?.tagName || "", previous: holder?.previousElementSibling?.tagName || "" };
    });
    assert(savedPlacement.parent !== "P" && savedPlacement.previous === "P", "image saved view is one valid sibling after its nearest block", savedPlacement);
  }
  if (name === "unordered-list" || name === "ordered-list" || name === "list-item") {
    const savedListPlacement = await commentTexts(page, visible, "#md-preview").evaluate((text) => {
      const holder = text.closest<HTMLElement>(".yunomi-inline-comment");
      return {
        holderTag: holder?.tagName || "",
        parentTag: holder?.parentElement?.tagName || "",
        holderValue: holder?.getAttribute("value") || "",
        previousLine: (holder?.previousElementSibling as HTMLElement | null)?.dataset.sourceLine || "",
      };
    });
    assert(
      savedListPlacement.holderTag === "LI" &&
        (savedListPlacement.parentTag === "UL" || savedListPlacement.parentTag === "OL") &&
        (savedListPlacement.parentTag !== "OL" || savedListPlacement.holderValue === "1") &&
        savedListPlacement.previousLine.length > 0,
      `${name}: saved comment remains a valid list sibling directly below its source item`,
      savedListPlacement,
    );
  }
  if (EVIDENCE_DIR && name === "heading") {
    await page.screenshot({ path: join(EVIDENCE_DIR, "02-saved-comment-both-panes.png"), fullPage: true });
  }

  await page.locator(`.yunomi-inline-comment-view:has-text("${visible}")`).first().click();
  if (name === "paragraph") {
    assert(await page.locator("#md-preview p + .yunomi-inline-comment-editor").count() === 1,
      "editing a paragraph draft keeps the editor below the paragraph within its section");
  }
  const edited = `edited ${name}`;
  await page.locator(".yunomi-inline-comment-editor #comment-input").fill(edited);
  await page.locator(".yunomi-inline-comment-editor #save-comment").click();
  await page.waitForFunction((text) => Array.from(document.querySelectorAll(".yunomi-inline-comment-text")).some((node) => (node.textContent || "").includes(text)), edited, { timeout: 5_000 });
  assert(await commentTexts(page, edited).count() === 1, `${name}: clicking the inline comment edits it in place without a duplicate view`);

  await page.locator(`.yunomi-inline-comment-view:has-text("${edited}")`).first().click();
  await page.locator(".yunomi-inline-comment-editor #comment-input").fill("");
  await page.locator(".yunomi-inline-comment-editor #save-comment").click();
  await page.waitForFunction((text) => !Array.from(document.querySelectorAll(".yunomi-inline-comment-text")).some((node) => (node.textContent || "").includes(text)), edited, { timeout: 5_000 });
  assert(await commentTexts(page, edited).count() === 0, `${name}: empty save deletes the comment`);
}

const server = await startServer();
let browser: Browser | null = null;
try {
  browser = await chromium.launch({ headless: true });
  const page = await browser.newPage({ viewport: { width: 1440, height: 1000 } });
  await page.goto(`http://127.0.0.1:${server.port}`, { waitUntil: "domcontentloaded" });
  await page.waitForSelector("#md-preview [data-source-line],#md-preview [data-source-start-line]", { timeout: 10_000 });
  await page.evaluate(() => document.querySelectorAll("details").forEach((element) => (element.open = true)));

  assert(await page.locator("#comment-card").count() === 0, "floating comment card is absent");
  const titlePath = await page.locator("header h1 .title-path").evaluate((element) => ({ text: element.textContent || "", display: getComputedStyle(element).display }));
  assert(titlePath.display !== "none" && titlePath.text.includes("project-alpha/docs"), "header shows project and relative directory path", titlePath);
  const headerScrollClip = await page.evaluate(() => {
    const header = document.querySelector("header")?.getBoundingClientRect();
    const left = document.querySelector<HTMLElement>(".md-left");
    const preview = document.querySelector<HTMLElement>(".md-preview");
    if (!header || !left || !preview) return null;
    const beforeGap = left.getBoundingClientRect().top - header.bottom;
    const previousMinHeight = preview.style.minHeight;
    preview.style.minHeight = "2000px";
    left.scrollTop = 120;
    const afterHeader = document.querySelector("header")!.getBoundingClientRect();
    const afterLeft = left.getBoundingClientRect();
    const heading = document.querySelector<HTMLElement>("#md-preview h1, #md-preview .md-heading-toggle");
    const headingTop = heading?.getBoundingClientRect().top ?? -1;
    left.scrollTop = 0;
    preview.style.minHeight = previousMinHeight;
    return {
      beforeGap,
      afterLeftTop: afterLeft.top,
      afterHeaderBottom: afterHeader.bottom,
      headingTop,
    };
  });
  assert(
    headerScrollClip !== null &&
      headerScrollClip.beforeGap <= 1 &&
      Math.abs(headerScrollClip.afterLeftTop - headerScrollClip.afterHeaderBottom) <= 1 &&
      headerScrollClip.headingTop <= headerScrollClip.afterHeaderBottom + 1,
    "preview scrolls away under the header edge instead of a gap below it",
    headerScrollClip,
  );
  const initialOverlaps = await layoutOverlaps(page);
  assert(initialOverlaps.length === 0, "rendered block elements do not overlap before an editor opens", initialOverlaps);
  if (EVIDENCE_DIR) {
    await page.locator("header").screenshot({ path: join(EVIDENCE_DIR, "00-header-project-path.png") });
  }

  const scrollBeforeOrderedListComment = await page.evaluate(() => ({
    window: scrollY,
    preview: document.querySelector<HTMLElement>(".md-left")?.scrollTop || 0,
  }));
  await page.locator("#md-preview ol[data-source-line]").first().evaluate((element) => (element as HTMLElement).click());
  await page.waitForSelector(".yunomi-inline-comment-editor #comment-input", { state: "visible" });
  const orderedListPlacement = await page.evaluate(() => {
    const selected = document.querySelector<HTMLElement>("#md-preview .preview-highlight");
    const mount = document.querySelector<HTMLElement>("#md-preview li.yunomi-inline-comment-editor-mount");
    const editor = mount?.querySelector<HTMLElement>(":scope > .yunomi-inline-comment-editor");
    const following = mount?.nextElementSibling as HTMLElement | null;
    if (!selected || !mount || !editor) return null;
    const selectedRect = selected.getBoundingClientRect();
    const editorRect = editor.getBoundingClientRect();
    return {
      selectedTag: selected.tagName,
      selectedLine: selected.dataset.sourceLine || "",
      selectedText: selected.textContent?.trim() || "",
      mountParent: mount.parentElement?.tagName || "",
      mountValue: mount.getAttribute("value") || "",
      previousLine: (mount.previousElementSibling as HTMLElement | null)?.dataset.sourceLine || "",
      followingLine: following?.dataset.sourceLine || "",
      editorBelowSelected: editorRect.top >= selectedRect.bottom,
      focused: document.activeElement?.id || "",
      windowScroll: scrollY,
      previewScroll: document.querySelector<HTMLElement>(".md-left")?.scrollTop || 0,
    };
  });
  assert(
    orderedListPlacement !== null &&
      orderedListPlacement.selectedTag === "LI" &&
      orderedListPlacement.selectedLine === "8" &&
      !orderedListPlacement.selectedText.includes("second ordered item") &&
      orderedListPlacement.mountParent === "OL" &&
      orderedListPlacement.mountValue === "1" &&
      orderedListPlacement.previousLine === "8" &&
      orderedListPlacement.followingLine === "9" &&
      orderedListPlacement.editorBelowSelected &&
      orderedListPlacement.focused !== "comment-input" &&
      orderedListPlacement.windowScroll === scrollBeforeOrderedListComment.window &&
      orderedListPlacement.previewScroll === scrollBeforeOrderedListComment.preview,
    "list-container entry opens below its first item without stealing focus or moving either scroll position",
    orderedListPlacement,
  );
  await page.locator('.yunomi-inline-comment-editor [data-action="cancel"]').click();

  await clickElement(page, "#md-preview p[data-source-start-line]");
  const paragraphEditorAlign = await page.evaluate(() => {
    const selected = document.querySelector<HTMLElement>("#md-preview p.preview-highlight");
    const editor = document.querySelector<HTMLElement>("#md-preview .yunomi-inline-comment-editor");
    if (!selected || !editor) return null;
    const walker = document.createTreeWalker(selected, NodeFilter.SHOW_TEXT);
    let glyphLeft = selected.getBoundingClientRect().left;
    let node: Node | null = walker.nextNode();
    while (node) {
      const text = node.textContent || "";
      const idx = text.search(/\S/);
      if (idx >= 0) {
        const range = document.createRange();
        range.setStart(node, idx);
        range.setEnd(node, Math.min(idx + 1, text.length));
        glyphLeft = range.getBoundingClientRect().left;
        break;
      }
      node = walker.nextNode();
    }
    return {
      glyphLeft,
      editorLeft: editor.getBoundingClientRect().left,
      highlightLeft: selected.getBoundingClientRect().left,
      boxShadow: getComputedStyle(selected).boxShadow,
      quoteVisible: (() => {
        const quote = editor.querySelector<HTMLElement>(".yunomi-inline-comment-context");
        if (!quote) return true;
        const box = quote.getBoundingClientRect();
        return box.width > 2 && box.height > 2 && getComputedStyle(quote).display !== "none";
      })(),
      hasStatusDot: !!editor.querySelector(".review-loop-status-dot"),
      hasAttach: !!editor.querySelector(".review-loop-reply-attach"),
      usesReplyForm: !!editor.querySelector(".review-loop-reply-form"),
      saveBg: getComputedStyle(editor.querySelector("#save-comment") as HTMLElement).backgroundColor,
      sendNowBg: getComputedStyle(editor.querySelector("#send-now-comment") as HTMLElement).backgroundColor,
      cancelBg: getComputedStyle(editor.querySelector("[data-action='cancel']") as HTMLElement).backgroundColor,
      panelBg: getComputedStyle(editor).backgroundColor,
      editorWidth: editor.getBoundingClientRect().width,
      cardMax: (() => {
        const sidebar = parseFloat(getComputedStyle(document.documentElement).getPropertyValue("--review-loop-sidebar-width"));
        return sidebar * 1.5;
      })(),
      saveLeft: editor.querySelector("#save-comment")?.getBoundingClientRect().left ?? -1,
      sendNowLeft: editor.querySelector("#send-now-comment")?.getBoundingClientRect().left ?? -1,
      sendNowColor: getComputedStyle(editor.querySelector("#send-now-comment") as HTMLElement).color,
      buttonTops: ["[data-action='cancel']", "#send-now-comment", "#save-comment"].map((selector) => {
        const button = editor.querySelector<HTMLElement>(selector);
        return button ? Math.round(button.getBoundingClientRect().top) : -1;
      }),
    };
  });
  assert(
    paragraphEditorAlign !== null &&
      Math.abs(paragraphEditorAlign.glyphLeft - paragraphEditorAlign.editorLeft) <= 2 &&
      Math.abs(paragraphEditorAlign.highlightLeft - paragraphEditorAlign.editorLeft) <= 2 &&
      !/\b0px 0px 0px 6px\b/.test(paragraphEditorAlign.boxShadow),
    "paragraph highlight and comment dialog share the first glyph's left edge",
    paragraphEditorAlign,
  );
  assert(
    paragraphEditorAlign !== null &&
      paragraphEditorAlign.quoteVisible === true &&
      paragraphEditorAlign.hasStatusDot === true &&
      paragraphEditorAlign.hasAttach === true &&
      paragraphEditorAlign.usesReplyForm === true &&
      paragraphEditorAlign.saveBg !== paragraphEditorAlign.sendNowBg &&
      paragraphEditorAlign.sendNowBg !== paragraphEditorAlign.cancelBg &&
      paragraphEditorAlign.saveBg !== paragraphEditorAlign.panelBg &&
      paragraphEditorAlign.sendNowBg !== paragraphEditorAlign.panelBg &&
      paragraphEditorAlign.saveLeft < paragraphEditorAlign.sendNowLeft &&
      paragraphEditorAlign.sendNowColor !== paragraphEditorAlign.sendNowBg &&
      Math.abs(paragraphEditorAlign.editorWidth - paragraphEditorAlign.cardMax) <= 2 &&
      paragraphEditorAlign.buttonTops.length === 3 &&
      paragraphEditorAlign.buttonTops.every((top) => top === paragraphEditorAlign.buttonTops[0]),
    "compose dialog shows the source quote with conversation width, reply chrome, and filled send now / save actions",
    paragraphEditorAlign,
  );
  await page.locator(".yunomi-inline-comment-editor #comment-input").fill("**testtest**");
  await page.locator(".yunomi-inline-comment-editor #comment-input").evaluate((el) => {
    const input = el as HTMLTextAreaElement;
    input.focus();
    input.setSelectionRange(0, input.value.length);
  });
  await page.locator(".yunomi-inline-comment-editor #save-comment").click();
  await page.waitForTimeout(150);
  const savedAfterPrimary = await page.evaluate(() => ({
    editors: document.querySelectorAll(".yunomi-inline-comment-editor").length,
    texts: Array.from(document.querySelectorAll(".yunomi-inline-comment-text")).map((node) => (node.textContent || "").trim()),
  }));
  assert(
    savedAfterPrimary.editors === 0 && savedAfterPrimary.texts.includes("testtest"),
    "Save keeps the typed draft instead of wiping back to idle",
    savedAfterPrimary,
  );
  await page.locator('.yunomi-inline-comment-view:has-text("testtest")').first().click();
  await page.locator(".yunomi-inline-comment-editor #comment-input").fill("");
  await page.locator(".yunomi-inline-comment-editor #save-comment").click();
  await clickElement(page, "#md-preview p[data-source-start-line]");
  await page.locator(".yunomi-inline-comment-editor #comment-input").fill("draft before fullscreen");
  await page.locator("#md-preview img:not(.timeline-thumb)").first().click();
  await page.waitForSelector("#image-fullscreen.visible");
  const fullscreenFocus = await page.evaluate(() => ({
    editorCount: document.querySelectorAll(".yunomi-inline-comment-editor").length,
    hiddenTextareaFocused: document.activeElement?.matches("#comment-input,.yunomi-inline-comment-editor textarea") || false,
    draft: localStorage.getItem(`yunomi:comments:${window.__YUNOMI_STORAGE_SCOPE__}`) || "",
  }));
  assert(fullscreenFocus.editorCount === 0 && !fullscreenFocus.hiddenTextareaFocused && fullscreenFocus.draft.includes("draft before fullscreen"), "opening fullscreen closes the editor, moves focus, and preserves the local draft", fullscreenFocus);
  const draftBeforeFullscreenShortcuts = fullscreenFocus.draft;
  await page.keyboard.press("i");
  await page.keyboard.press("Enter");
  const fullscreenShortcutState = await page.evaluate(() => ({
    editorCount: document.querySelectorAll(".yunomi-inline-comment-editor").length,
    draft: localStorage.getItem(`yunomi:comments:${window.__YUNOMI_STORAGE_SCOPE__}`) || "",
  }));
  assert(fullscreenShortcutState.editorCount === 0 && fullscreenShortcutState.draft === draftBeforeFullscreenShortcuts, "fullscreen blocks i and Enter comment shortcuts without creating a draft", fullscreenShortcutState);
  await page.locator("#img-fs-close").click();
  await page.waitForSelector("#image-fullscreen.visible", { state: "hidden" });
  await page.waitForSelector(".yunomi-inline-comment-editor #comment-input", { state: "visible" });
  await page.locator('.yunomi-inline-comment-editor [data-action="cancel"]').click();
  await page.locator('.yunomi-inline-comment-view:has-text("draft before fullscreen")').first().click();
  await page.locator(".yunomi-inline-comment-editor #comment-input").fill("");
  await page.locator(".yunomi-inline-comment-editor #save-comment").click();

  const targets: Array<[string, string]> = [
    ["heading", "#md-preview h1[data-source-line]"], ["paragraph", "#md-preview p[data-source-start-line]"],
    ["unordered-list", "#md-preview ul[data-source-line]"], ["list-item", "#md-preview li[data-source-line]"],
    ["ordered-list", "#md-preview ol[data-source-line]"], ["blockquote", "#md-preview blockquote[data-source-line]"],
    ["horizontal-rule", "#md-preview hr[data-source-line]"], ["code", "#md-preview pre[data-source-start-line]"],
    ["table-header", "#md-preview table:not(.frontmatter-table) th[data-source-line]"],
    ["table-cell", "#md-preview table:not(.frontmatter-table) td[data-source-line]"],
    ["image", "#md-preview img:not(.timeline-thumb)"], ["video", "#md-preview video.video-preview"],
    ["mermaid", "#md-preview .mermaid-container[data-source-start-line]"], ["details", "#md-preview details[data-source-line]"],
    ["raw-html", "#md-preview .markdown-html-block[data-source-line]"],
  ];
  for (const [name, selector] of targets) await exerciseType(page, name, selector);

  if (await page.locator(".md-layout.preview-only").count()) {
    await page.locator("#view-toggle").click();
    await page.waitForSelector(".md-layout:not(.preview-only) .md-right", { state: "visible" });
  }
  await clickElement(page, "td[data-row]:not(#md-preview *)");
  await page.locator(".yunomi-inline-comment-editor #comment-input").fill("survives reload");
  await page.locator(".yunomi-inline-comment-editor #save-comment").click();
  assert(await commentTexts(page, "survives reload", '.yunomi-inline-comment[data-comment-surface="source"]').count() === 1, "saved source comment stays at its clicked source surface");
  await page.locator('.yunomi-inline-comment[data-comment-surface="source"] .yunomi-inline-comment-view:has-text("survives reload")').click();
  await page.locator(".yunomi-inline-comment-editor #comment-input").fill("survives reload");
  const storageBefore = await page.evaluate(() => localStorage.getItem(`yunomi:comments:${window.__YUNOMI_STORAGE_SCOPE__}`) || "");
  assert(storageBefore.includes("survives reload") && storageBefore.includes('"pending":true') && storageBefore.includes('"sent":false'), "localStorage preserves the pending review state");
  assert(
    /^Drafts\s+\d+$/.test(await page.locator("#pill-comments").textContent() || ""),
    "the header identifies its count as unsubmitted drafts rather than saved review threads",
  );
  assert(await page.locator("#pill-comments").isVisible(), "the Drafts button appears when an unsubmitted draft exists");
  assert(
    (await page.locator("#comment-list-minimize").textContent() || "").trim() === "−",
    "Drafts minimize uses the same minus control as the chat sidebar",
  );

  if (await page.locator(".comment-list.collapsed").count() > 0) {
    await page.locator("#pill-comments").click();
    await page.waitForSelector(".comment-list:not(.collapsed)", { state: "visible" });
  }
  await page.waitForFunction(() => {
    const panel = document.querySelector<HTMLElement>(".comment-list");
    const trigger = document.querySelector<HTMLElement>("#pill-comments");
    return panel && trigger && Math.abs(panel.getBoundingClientRect().right - trigger.getBoundingClientRect().right) <= 1;
  });
  const expandedLayout = await page.evaluate(() => {
    const panel = document.querySelector<HTMLElement>(".comment-list");
    const trigger = document.querySelector<HTMLElement>("#pill-comments");
    if (!panel || !trigger) return null;
    const panelRect = panel.getBoundingClientRect();
    const triggerRect = trigger.getBoundingClientRect();
    return {
      panelTop: panelRect.top,
      panelRight: panelRect.right,
      panelBottom: panelRect.bottom,
      triggerBottom: triggerRect.bottom,
      triggerRight: triggerRect.right,
      viewportWidth: innerWidth,
      viewportHeight: innerHeight,
    };
  });
  assert(
    expandedLayout !== null &&
      expandedLayout.panelTop >= expandedLayout.triggerBottom &&
      Math.abs(expandedLayout.panelRight - expandedLayout.triggerRight) <= 1 &&
      expandedLayout.panelRight <= expandedLayout.viewportWidth &&
      expandedLayout.panelBottom <= expandedLayout.viewportHeight,
    "Drafts panel opens as a viewport-contained popover below the header button",
    expandedLayout,
  );
  await page.locator("#comment-list-minimize").click();
  assert(await page.locator(".comment-list.collapsed").count() === 1, "Drafts panel can be minimized without deleting comments");
  await page.locator("#pill-comments").click();
  await page.waitForSelector(".comment-list:not(.collapsed)", { state: "visible" });
  assert(await page.locator("#comment-list li[data-key]").count() > 0, "Minimized Drafts panel restores its existing comments");
  if (EVIDENCE_DIR) {
    await page.screenshot({ path: join(EVIDENCE_DIR, "04-comments-clear-media-sidebar.png"), fullPage: true });
  }

  await page.locator("#media-sidebar-toggle").click();
  await page.waitForFunction(() => {
    const panel = document.querySelector<HTMLElement>(".comment-list");
    const trigger = document.querySelector<HTMLElement>("#pill-comments");
    if (!panel || !trigger) return false;
    return Math.abs(panel.getBoundingClientRect().right - trigger.getBoundingClientRect().right) <= 1;
  });
  assert(true, "Comments panel stays anchored to its header button when the media sidebar is collapsed");
  await page.locator("#media-sidebar-toggle").click();
  await page.waitForFunction(() => {
    const panel = document.querySelector<HTMLElement>(".comment-list");
    const trigger = document.querySelector<HTMLElement>("#pill-comments");
    return panel && trigger && Math.abs(panel.getBoundingClientRect().right - trigger.getBoundingClientRect().right) <= 1;
  });

  await page.reload({ waitUntil: "domcontentloaded" });
  await page.waitForSelector(".yunomi-inline-comment-editor #comment-input", { state: "visible" });
  const restoredEditingState = await page.evaluate(() => ({
    editors: document.querySelectorAll(".yunomi-inline-comment-editor").length,
    previewViews: document.querySelectorAll('.yunomi-inline-comment[data-comment-surface="preview"] .yunomi-inline-comment-view').length,
    sourceViews: document.querySelectorAll('.yunomi-inline-comment[data-comment-surface="source"] .yunomi-inline-comment-view').length,
  }));
  assert(restoredEditingState.editors === 1 && restoredEditingState.previewViews === 0 && restoredEditingState.sourceViews === 0, "restore shows one editor without any duplicate saved view", restoredEditingState);
  assert(await page.locator('.yunomi-inline-comment-editor[data-comment-surface="source"]').count() === 1, "reload restores the source editor at its clicked surface");
  await page.locator(".yunomi-inline-comment-editor #save-comment").click();
  await page.waitForFunction(() => document.querySelectorAll('.yunomi-inline-comment-view:has(.yunomi-inline-comment-text)').length === 1);
  assert(await commentTexts(page, "survives reload").count() === 1, "reload restore recreates one canonical inline comment after editing finishes");
  assert(await commentTexts(page, "survives reload", '.yunomi-inline-comment[data-comment-surface="source"]').count() === 1, "reload restore keeps the saved view at its clicked source surface");
  assert(await page.locator('.yunomi-inline-comment-view:has-text("survives reload") .yunomi-inline-comment-pending').count() === 1, "reload restore keeps one Pending badge on the canonical view");
  if (EVIDENCE_DIR) {
    await page.screenshot({ path: join(EVIDENCE_DIR, "03-comment-restored-after-reload.png"), fullPage: true });
  }
  if (await page.locator(".comment-list.collapsed").count() > 0) {
    await page.locator("#pill-comments").click();
    await page.waitForSelector(".comment-list:not(.collapsed)", { state: "visible" });
  }
  await page.locator("#comment-list li[data-key] button").click();
  await page.waitForSelector(".yunomi-inline-comment-editor #comment-input", { state: "visible" });
  await page.locator(".yunomi-inline-comment-editor #comment-input").fill("");
  await page.locator(".yunomi-inline-comment-editor #save-comment").click();
  await page.waitForFunction(() => {
    const panel = document.querySelector(".comment-list");
    const pill = document.querySelector("#pill-comments");
    return !!panel && panel.classList.contains("collapsed") && !!pill && getComputedStyle(pill).display === "none";
  });
  const emptyDraftsLayout = await page.evaluate(() => {
    const panel = document.querySelector<HTMLElement>(".comment-list");
    const pill = document.querySelector<HTMLElement>("#pill-comments");
    if (!panel) return null;
    const rect = panel.getBoundingClientRect();
    return {
      left: rect.left,
      top: rect.top,
      collapsed: panel.classList.contains("collapsed"),
      pillDisplay: pill ? getComputedStyle(pill).display : "missing",
    };
  });
  assert(
    emptyDraftsLayout !== null &&
      emptyDraftsLayout.collapsed &&
      emptyDraftsLayout.pillDisplay === "none" &&
      emptyDraftsLayout.left > 8,
    "deleting the last draft collapses the panel instead of parking it at the viewport origin",
    emptyDraftsLayout,
  );
  const headingSection = page.locator("#md-preview details.heading-toggle:has(> summary > h1)");
  await headingSection.locator(":scope > summary .heading-toggle-icon").click();
  assert(await headingSection.getAttribute("open") === null, "the icon collapses H1");
  await headingSection.locator(":scope > summary > h1").click();
  await headingSection.locator(":scope > .toggle-content > .yunomi-inline-comment-editor:first-child").waitFor();
  assert(await headingSection.getAttribute("open") !== null, "commenting on a collapsed H1 reveals the editor");
  await page.locator("#comment-input").fill("Review the heading");
  await page.locator("#send-now-comment").click();
  for (const stage of ["after send", "after reload"]) {
    if (stage === "after reload") await page.reload({ waitUntil: "domcontentloaded" });
    const thread = page.locator("#md-preview .review-loop-inline").filter({ hasText: "Review the heading" });
    await thread.waitFor({ state: "visible" });
    assert(await thread.evaluate(el => el.matches("details:has(> summary > h1) > .toggle-content > :first-child")),
      `sent comment stays immediately under H1 ${stage}`);
  }
  assert(!server.output().includes("TypeError") && !server.output().includes("ReferenceError"), "server output has no runtime JS errors", server.output());
} finally {
  if (browser) await browser.close();
  await stopServer(server.proc);
  rmSync(WORK_DIR, { recursive: true, force: true });
}

if (failures > 0) process.exit(1);
