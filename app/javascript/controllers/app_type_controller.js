import { Controller } from "@hotwired/stimulus"

// The app form's type: shows the settings that belong to it, and on a new app fills
// in its defaults (each choice carries them; see AppType).
export default class extends Controller {
  static targets = ["rails"]

  connect() {
    this.#toggle()
  }

  change({ target }) {
    this.#fill(JSON.parse(target.dataset.defaults || "{}"))
    this.#toggle()
  }

  #fill(defaults) {
    Object.entries(defaults).forEach(([name, value]) => {
      const field = this.element.querySelector(`[name="app[${name}]"]:not([type=hidden])`)
      if (typeof value === "boolean") field.checked = value
      else field.value = value
    })
  }

  #method(name) {
    return this.element.querySelector(`input[name="app[deploy_method]"][value=${name}]`)
  }

  #toggle() {
    const rails = this.element.querySelector("input[name='app[app_type]']:checked")?.value === "rails"
    this.railsTargets.forEach(element => { element.hidden = !rails })
    if (!rails && this.#method("native").checked) this.#method("docker").click()
  }
}
