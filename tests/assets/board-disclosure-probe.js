// Runs inside a real browser after the shipped board has rendered (see
// tests/fm-bearings-board-render.test.sh). It drives the first Captain's Call
// card like a person would - toggle the disclosure, answer with it closed -
// and writes what it observed into <pre id="disclosure-probe"> as JSON.
window.addEventListener("load", function () {
  var out = {};
  var card = document.querySelector(".bb-decision");
  var btn = card.querySelector(".bb-more__btn");
  var panel = card.querySelector(".bb-more__panel");
  var form = card.querySelector("form");
  var shown = function (n) { return n.getBoundingClientRect().height > 0; };

  out.button = {
    tag: btn.tagName, type: btn.type, tabIndex: btn.tabIndex,
    insideForm: !!btn.closest("form"),
    controlsPanel: btn.getAttribute("aria-controls") === panel.id,
    label: btn.textContent.trim()
  };
  out.initial = { expanded: btn.getAttribute("aria-expanded"), panelShown: shown(panel) };

  // Activating the toggle must expand and collapse without queuing an answer.
  btn.click();
  out.opened = {
    expanded: btn.getAttribute("aria-expanded"), panelShown: shown(panel),
    queuedCalls: window.__queued.length,
    panelHeight: panel.getBoundingClientRect().height,
    panelOverflowsX: panel.scrollWidth > panel.clientWidth,
    pageWidth: document.documentElement.scrollWidth,
    viewport: document.documentElement.clientWidth,
    viewportHeight: window.innerHeight,
    submitRight: form.querySelector("button[type=submit]").getBoundingClientRect().right,
    submitInCard: card.contains(form.querySelector("button[type=submit]"))
  };
  btn.click();
  out.closed = { expanded: btn.getAttribute("aria-expanded"), panelShown: shown(panel) };

  // With the disclosure closed, picking an option and submitting still queues.
  form.querySelector("input[type=radio]").checked = true;
  form.querySelector("button[type=submit]").click();
  out.answered = {
    expanded: btn.getAttribute("aria-expanded"), panelShown: shown(panel),
    queued: window.__queued, isQueued: card.classList.contains("is-queued")
  };

  var p = document.createElement("pre");
  p.id = "disclosure-probe";
  p.textContent = JSON.stringify(out);
  document.body.appendChild(p);
});
