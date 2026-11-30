import { describe, expect, it } from "vitest"
import { renderReviewMarkdown } from "./reviewMarkdown.ts"

describe("review markdown rendering", () => {
  it("escapes raw HTML and removes remote images", () => {
    const html = renderReviewMarkdown('<img src="https://tracker.invalid/pixel"> ![diagram](https://tracker.invalid/image.png)')
    expect(html).not.toContain("<img")
    expect(html).toContain("&lt;img")
    expect(html).toContain("Image omitted: diagram")
  })

  it("keeps safe external links and suppresses unsafe or relative targets", () => {
    const html = renderReviewMarkdown("[docs](https://example.test/docs) [bad](javascript:alert(1)) [file](../src/Main.java)")
    expect(html).toContain('href="https://example.test/docs"')
    expect(html).toContain('rel="noopener noreferrer nofollow"')
    expect(html).not.toContain("javascript:")
    expect(html).not.toContain("../src/Main.java\"")
  })
})
