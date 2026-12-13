"use strict";

// The popup never talks to a server. It hands a draft to JobHunter's native helper. With "Save straight
// away" on, JobHunter saves it at once and confirms with a notification, unless something needs a look
// (a likely duplicate, a missing field), in which case it opens Quick Add prefilled. With it off,
// Quick Add always opens and the application is saved when the user presses Save there.
const NATIVE_HOST = "com.jobhunter.native";
const AUTOSAVE_KEY = "jobhunter.autosave";

const form = document.getElementById("application-form");
const submitButton = document.getElementById("submit");
const companyInput = document.getElementById("company");
const message = document.getElementById("message");
const stats = document.getElementById("stats");
const autosaveInput = document.getElementById("autosave");
const extensionApi = typeof browser !== "undefined" ? browser : chrome;

// The choice is remembered in the popup's own storage; it never leaves the browser.
function loadAutosave() {
  try {
    const stored = window.localStorage.getItem(AUTOSAVE_KEY);
    autosaveInput.checked = stored === null ? true : stored === "1";
  } catch (_error) {
    autosaveInput.checked = true;
  }
}

autosaveInput.addEventListener("change", function () {
  try {
    window.localStorage.setItem(AUTOSAVE_KEY, autosaveInput.checked ? "1" : "0");
  } catch (_error) {
    // Not remembered; the checkbox still applies to this send.
  }
});

function clean(value) {
  return value.trim();
}

function showMessage(text, kind) {
  message.textContent = text;
  message.className = "message" + (kind ? " " + kind : "");
}

function draftFromTitle(title) {
  if (!title) {
    return {};
  }
  const separators = [" | ", " - ", " at ", " @ "];
  for (const separator of separators) {
    if (title.includes(separator)) {
      const parts = title.split(separator).map(clean).filter(Boolean);
      if (parts.length >= 2) {
        return {role: parts[0], company: parts[parts.length - 1]};
      }
    }
  }
  return {role: title};
}

function isWebUrl(url) {
  return typeof url === "string" && (url.startsWith("http://") || url.startsWith("https://"));
}

async function prefillFromActiveTab() {
  try {
    const tabs = await extensionApi.tabs.query({active: true, currentWindow: true});
    const tab = tabs && tabs[0];
    if (!tab) {
      return;
    }
    // Only a web page's address: the helper refuses any other link (about:, file:, the browser's
    // own pages), and the whole capture with it.
    if (isWebUrl(tab.url) && !form.elements.url.value) {
      form.elements.url.value = tab.url;
    }
    const draft = draftFromTitle(tab.title || "");
    if (draft.company && !form.elements.company.value) {
      form.elements.company.value = draft.company;
    }
    if (draft.role && !form.elements.role.value) {
      form.elements.role.value = draft.role;
    }
  } catch (_error) {
    // Reading the tab is a convenience; manual entry always works.
  }
}

form.addEventListener("submit", async function (event) {
  event.preventDefault();
  if (!form.reportValidity()) {
    return;
  }

  submitButton.disabled = true;
  submitButton.textContent = "Sending...";
  showMessage("");

  try {
    const reply = await extensionApi.runtime.sendNativeMessage(NATIVE_HOST, {
      company: clean(form.elements.company.value),
      role: clean(form.elements.role.value),
      title: clean(form.elements.role.value),
      url: clean(form.elements.url.value),
      source: clean(form.elements.source.value),
      work_mode: clean(form.elements.work_mode.value),
      notes: clean(form.elements.notes.value),
      autosave: autosaveInput.checked
    });
    // Only the helper knows whether JobHunter actually opened, so believe its answer.
    if (!reply || reply.ok !== true) {
      throw new Error(reply && reply.message ? reply.message : "JobHunter did not answer.");
    }
    const autosave = autosaveInput.checked;
    form.reset();
    autosaveInput.checked = autosave;
    companyInput.focus();
    showMessage(reply.message || "Opened in JobHunter. Review it there and press Save.", "success");
    // The app rewrites the counts file on the reload that follows a save.
    if (autosave) {
      setTimeout(refreshStats, 1500);
    }
  } catch (error) {
    const text = error && error.message ? error.message : "";
    const helperMissing = /not found|forbidden|disconnected|Native host/i.test(text);
    showMessage(
      helperMissing
        ? "JobHunter's browser helper is not installed. In JobHunter, open Settings and choose Install Browser Helper."
        : text || "Could not reach JobHunter.",
      "error"
    );
  } finally {
    submitButton.disabled = false;
    submitButton.textContent = "Send to JobHunter";
  }
});

// Counts come from a small file the app writes, read by the helper. They update whenever the app reloads.
async function refreshStats() {
  try {
    const reply = await extensionApi.runtime.sendNativeMessage(NATIVE_HOST, {type: "stats"});
    if (reply && reply.ok && reply.stats) {
      const updated = new Date(reply.stats.updatedAt);
      const when = isNaN(updated) ? "" : " · updated " + updated.toLocaleTimeString([], {hour: "2-digit", minute: "2-digit"});
      stats.textContent = reply.message + when;
    } else {
      stats.textContent = reply && reply.message ? reply.message : "";
    }
  } catch (_error) {
    stats.textContent = "";  // the submit path explains a missing helper
  }
}

loadAutosave();
prefillFromActiveTab();
refreshStats();
