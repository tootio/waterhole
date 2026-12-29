// Whether a decision (or its undo) was sent and the page that answers it is not
// there yet. The shortcuts wait for that: until then they would act on the
// request just decided, not on the next one.
let inFlight = false

const isDecision = (form) => new URL(form.action, location.href).pathname.endsWith("/decision")

document.addEventListener("turbo:submit-start", ({ target }) => { if (isDecision(target)) inFlight = true })
// After a success, not before the page it redirects to has loaded.
document.addEventListener("turbo:submit-end", ({ target, detail }) => {
  if (isDecision(target) && !detail.success) inFlight = false
})
document.addEventListener("turbo:load", () => { inFlight = false })

export function decisionInFlight() { return inFlight }
