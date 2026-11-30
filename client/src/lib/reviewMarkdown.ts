import { Marked } from "marked"
import { escapeHtml } from "./markdown.ts"

const renderer = new Marked({
  gfm: true,
  renderer: {
    link({ href, title, text }) {
      if (!href) return text
      let url: URL
      try { url = new URL(href) } catch { return text }
      if (!["https:", "http:", "mailto:"].includes(url.protocol)) return text
      const titleAttr = title ? ` title="${escapeHtml(title)}"` : ""
      return `<a href="${escapeHtml(url.href)}"${titleAttr} target="_blank" rel="noopener noreferrer nofollow">${text}</a>`
    },
    image({ text }) {
      return `<span class="review-image-omitted">[Image omitted${text ? `: ${escapeHtml(text)}` : ""}]</span>`
    },
  },
})

export function renderReviewMarkdown(markdown: string): string {
  if (!markdown) return ""
  return renderer.parse(escapeHtml(markdown), { async: false }) as string
}
