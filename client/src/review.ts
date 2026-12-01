import { mount } from "svelte"
import "./reviewTokens.css"
import ReviewApp from "./ReviewApp.svelte"

const dataElement = document.getElementById("review-data")
const target = document.getElementById("review-root")

if (target) {
  const reviewWindow = window as Window & { REVIEW_DATA?: unknown }
  let review = reviewWindow.REVIEW_DATA
  if (review === undefined && dataElement) {
    try {
      review = JSON.parse(dataElement.textContent ?? "")
      reviewWindow.REVIEW_DATA = review
    } catch {
      review = null
    }
  }
  mount(ReviewApp, { target, props: { review } })
}
