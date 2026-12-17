import { Controller } from "@hotwired/stimulus"

// Step 3 of the DNS instructions: whom the record names as owner. The records
// below follow the field as it changes, so that nobody copies one that names
// someone they just removed. Without JavaScript, "Update record" does that.
export default class extends Controller {
  static targets = [ "record", "chosen", "invalid" ]

  // DnsAllowlist::OWNER: anything else names nobody.
  static username = /^@?([a-z0-9_](?:[a-z0-9_.-]{0,62}[a-z0-9_])?)$/i

  change(event) {
    const entered = event.target.value.trim()
    const name = entered.match(this.constructor.username)?.[1]
    const owner = name ? `; owner=${name}` : ""
    // The last thing in a record, which ends with a quote in a zone file.
    const update = (record) => record.replace(/(?:; owner=[^"]*)?("?)$/, (_, quote) => owner + quote)

    this.recordTargets.forEach((element) => {
      if ("clipboardValue" in element.dataset) element.dataset.clipboardValue = update(element.dataset.clipboardValue)
      else element.textContent = update(element.textContent)
    })
    this.chosenTarget.value = event.target.value
    this.chosenTarget.disabled = false

    // Only said when they leave the field: "avery." may become avery.smith.
    const invalid = entered !== "" && !name
    if (invalid && event.type !== "change") return

    this.invalidTarget.hidden = !invalid
    event.target.setAttribute("aria-invalid", invalid)
  }
}
