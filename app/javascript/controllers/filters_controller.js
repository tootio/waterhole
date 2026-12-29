import { Controller } from "@hotwired/stimulus"

// On a phone the queue's filters would fill the first screen, so all but the
// search are behind a button there (_filters.html.erb has the CSS). The button
// says how many are set: a filter must not narrow the list unseen.
export default class extends Controller {
  static targets = ["toggle", "count"]
  static values = { defaults: Object }

  connect() {
    this.open = false
    this.render()
  }

  toggle() {
    this.open = !this.open
    this.render()
  }

  // Also after a refresh morph, which puts back the server's markup.
  render() {
    this.element.toggleAttribute("data-open", this.open)
    this.toggleTarget.setAttribute("aria-expanded", this.open)

    const active = this.active
    this.countTarget.textContent = active > 0 ? ` (${active})` : ""
  }

  get active() {
    const data = new FormData(this.element)
    return Object.entries(this.defaultsValue).filter(([name, defaults]) => {
      const chosen = [...data.getAll(name), ...data.getAll(`${name}[]`)].filter(value => value !== "")
      return chosen.sort().join() !== defaults.join()
    }).length
  }
}
