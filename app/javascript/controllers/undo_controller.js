import { Controller } from "@hotwired/stimulus"
import { isTyping } from "lib/typing"

// One decision that can still be undone (shared/_undo_tray.html.erb): counts
// down, and takes "u" for the latest one. The server holds the decision and
// sends it, so nothing here decides whether undoing still works.
export default class extends Controller {
  static targets = ["countdown", "button"]
  static values = { seconds: Number }

  connect() {
    this.onKeydown = this.handle.bind(this)
    document.addEventListener("keydown", this.onKeydown)
  }

  disconnect() {
    clearTimeout(this.timer)
    document.removeEventListener("keydown", this.onKeydown)
  }

  // Seconds left rather than a time of day: the browser's clock may be off.
  // Also fires when a morph brings a newer number.
  secondsValueChanged() {
    this.deadline = performance.now() + this.secondsValue * 1000
    this.render()
  }

  render() {
    clearTimeout(this.timer)

    // Late when the page was rendered already, so the jobs are behind, and
    // undoing works until they catch up.
    if (this.secondsValue <= 0) {
      this.countdownTarget.textContent = "soon"
      return
    }

    const left = this.deadline - performance.now()
    if (left > 0) {
      this.countdownTarget.textContent = `in ${Math.ceil(left / 1000)} s`
      this.timer = setTimeout(() => this.render(), left % 1000 || 1000)
      return
    }

    this.countdownTarget.textContent = "now…"
    if (this.buttonTarget === document.activeElement) {
      document.getElementById("main-content")?.focus({ preventScroll: true })
    }
    this.buttonTarget.hidden = true
  }

  handle(event) {
    if (event.key !== "u" || event.repeat || event.metaKey || event.ctrlKey || event.altKey || isTyping()) return
    if (document.querySelector("dialog[open]")) return
    // The first in the tray is the latest.
    if (document.querySelector("[data-controller~=undo]") !== this.element || this.buttonTarget.hidden) return

    event.preventDefault()
    this.buttonTarget.form.requestSubmit()
  }
}
