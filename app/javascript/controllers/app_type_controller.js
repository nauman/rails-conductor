import { Controller } from "@hotwired/stimulus"

// The app form's type: shows the settings that belong to it, and on a new app fills
// in its defaults (each choice carries them; see AppType). An app that stops being a
// Rails app stops running db:migrate too: its next deploy would fail on it. The box for
// that is never hidden while it is ticked.
export default class extends Controller {
  static targets = ["rails", "migrations"]

  connect() {
    this.first = { rails: this.#rails, migrates: this.#migrates.checked }
    this.wasRails = this.first.rails
    this.#toggle()
  }

  change({ target }) {
    if (target.dataset.defaults) this.#fill(JSON.parse(target.dataset.defaults))
    else this.#followType()
    this.#toggle()
  }

  #fill(defaults) {
    Object.entries(defaults).forEach(([name, value]) => {
      const field = this.element.querySelector(`[name="app[${name}]"]:not([type=hidden])`)
      if (typeof value === "boolean") field.checked = value
      else field.value = value
    })
  }

  #followType() {
    const rails = this.#rails
    if (rails !== this.wasRails) this.#migrates.checked = rails && (!this.first.rails || this.first.migrates)
    this.wasRails = rails
  }

  get #rails() {
    return this.element.querySelector("input[name='app[app_type]']:checked")?.value === "rails"
  }

  get #migrates() {
    return this.element.querySelector("input[type=checkbox][name='app[migrates]']")
  }

  #method(name) {
    return this.element.querySelector(`input[name="app[deploy_method]"][value=${name}]`)
  }

  #toggle() {
    const rails = this.#rails
    this.railsTargets.forEach(element => { element.hidden = !rails })
    this.migrationsTarget.hidden = !rails && !this.#migrates.checked
    if (!rails && this.#method("native").checked) this.#method("docker").click()
  }
}
