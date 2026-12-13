(function () {
  var body = document.body;
  var filterForm = document.querySelector("form.filters");
  var filterKey = "job-hunter.filters.v1";
  var listContextKey = "job-hunter.list-context.v1:" + window.location.pathname + window.location.search;
  function storage(kind) { try { return window[kind]; } catch (_) { return null; } }
  document.querySelectorAll("[data-filter-remove]").forEach(function (chip) {
    chip.addEventListener("click", function (event) {
      event.preventDefault();
      var url = new URL(window.location.href);
      url.searchParams.delete(chip.dataset.filterRemove);
      try {
        var current = JSON.parse(storage("localStorage").getItem(filterKey) || "{}");
        delete current[chip.dataset.filterRemove];
        storage("localStorage").setItem(filterKey, JSON.stringify(current));
      } catch (_) {}
      ["imported_created", "imported_updated", "imported_skipped", "imported_errors", "imported_not_applied"].forEach(function (key) { url.searchParams.delete(key); });
      window.location.href = url.pathname + (url.search ? url.search : "");
    });
  });
  if (filterForm) {
    var saved = null;
    try { saved = JSON.parse(storage("localStorage").getItem(filterKey) || "null"); } catch (_) {}
    var params = new URLSearchParams(window.location.search);
    var reset = params.get("reset") === "1";
    if (reset) { try { storage("localStorage").removeItem(filterKey); } catch (_) {} }
    var explicit = reset || ["q", "status", "source", "work_mode", "sort", "visibility"].some(function (key) { return params.has(key); });
    if (explicit && !reset) {
      var explicitState = {};
      var defaults = {sort: "applied_status_updated", visibility: "active"};
      ["q", "status", "source", "work_mode", "sort", "visibility"].forEach(function (key) {
        var field = filterForm.elements[key];
        if (!field) return;
        var value = params.has(key) ? (params.get(key) || "") : (defaults[key] || "");
        if (value && field.tagName === "SELECT" && !Array.prototype.some.call(field.options, function (option) { return option.value === value; })) value = "";
        field.value = value;
        explicitState[key] = value;
      });
      try { storage("localStorage").setItem(filterKey, JSON.stringify(explicitState)); } catch (_) {}
    }
    if (!explicit && saved) {
      var allowed = {q: true, status: true, source: true, work_mode: true, sort: true, visibility: true};
      var defaults = {sort: "applied_status_updated", visibility: "active"};
      var canonical = new URLSearchParams();
      Object.keys(saved).forEach(function (key) {
        var field = filterForm.elements[key];
        if (!allowed[key] || !field || typeof saved[key] !== "string") return;
        var value = saved[key];
        if (field.tagName === "SELECT" && value && !Array.prototype.some.call(field.options, function (option) { return option.value === value; })) value = defaults[key] || "";
        field.value = value;
        if (value) canonical.set(key, value);
      });
      ["sort", "visibility"].forEach(function (key) {
        if (!Object.prototype.hasOwnProperty.call(saved, key)) canonical.set(key, defaults[key]);
      });
      ["imported_created", "imported_updated", "imported_skipped", "imported_errors", "imported_not_applied"].forEach(function (key) {
        if (params.has(key)) canonical.set(key, params.get(key));
      });
      var canonicalUrl = canonical.toString() ? window.location.pathname + "?" + canonical.toString() : window.location.pathname;
      if (canonicalUrl !== window.location.pathname + window.location.search) {
        window.location.replace(canonicalUrl);
        return;
      }
    }
    filterForm.addEventListener("submit", function () {
      var state = {}; ["q", "status", "source", "work_mode", "sort", "visibility"].forEach(function (key) { var field = filterForm.elements[key]; if (field) state[key] = field.value; });
      try { storage("localStorage").setItem(filterKey, JSON.stringify(state)); } catch (_) {}
    });
  }
  try {
    var session = storage("sessionStorage");
    var savedContext = JSON.parse(session.getItem(listContextKey) || "null");
    if (savedContext) {
      window.requestAnimationFrame(function () {
        if (typeof savedContext.scrollY === "number") window.scrollTo(0, savedContext.scrollY);
        if (savedContext.selected) {
          var focused = document.getElementById(savedContext.selected);
          if (focused) focused.focus({preventScroll: true});
        }
      });
    }
    window.addEventListener("beforeunload", function () {
      session.setItem(listContextKey, JSON.stringify({scrollY: window.scrollY, selected: document.activeElement && document.activeElement.id || null}));
    });
  } catch (_) {}

  var selectAll = document.querySelector("[data-select-all]");
  var applicationChecks = document.querySelectorAll("input[name='application_ids']");
  var bulkSelectCells = document.querySelectorAll("[data-bulk-select]");
  var rowActionCells = document.querySelectorAll("[data-row-actions]");
  var bulkPanel = document.getElementById("bulk-edit-panel");
  var bulkCancel = document.getElementById("bulk-mode-cancel");
  function setBulkMode(enabled) {
    document.body.classList.toggle("bulk-mode", enabled);
    bulkSelectCells.forEach(function (cell) { cell.hidden = !enabled; });
    rowActionCells.forEach(function (cell) { cell.hidden = enabled; });
    if (!enabled) {
      applicationChecks.forEach(function (checkbox) { checkbox.checked = false; });
      if (selectAll) { selectAll.checked = false; }
    }
  }
  if (bulkPanel) {
    bulkPanel.addEventListener("toggle", function () {
      setBulkMode(bulkPanel.open);
    });
  }
  if (bulkCancel) {
    bulkCancel.addEventListener("click", function () {
      if (bulkPanel) { bulkPanel.open = false; }
      setBulkMode(false);
    });
  }
  if (selectAll) {
    selectAll.addEventListener("change", function () {
      applicationChecks.forEach(function (checkbox) {
        checkbox.checked = selectAll.checked;
      });
    });
  }

  function refreshColorSelect(select) {
    var kind = select.dataset.colorKind;
    var currentPrefix = kind + "-";
    select.className = select.className
      .split(/\s+/)
      .filter(function (className) {
        return className.indexOf(currentPrefix) !== 0;
      })
      .join(" ");
    if (select.value) {
      select.classList.add(currentPrefix + select.value);
    }
  }

  document.querySelectorAll(".color-coded-select[data-color-kind]").forEach(function (select) {
    refreshColorSelect(select);
    select.addEventListener("change", function () {
      refreshColorSelect(select);
    });
  });

  document.querySelectorAll(".application-row[data-view-url]").forEach(function (row) {
    function openDetails(event) {
      if (document.body.classList.contains("bulk-mode")) {
        return;
      }
      if (event.target.closest("a, button, form, input, select, textarea, details")) {
        return;
      }
      window.location.href = row.dataset.viewUrl;
    }

    row.addEventListener("click", openDetails);
    row.addEventListener("keydown", function (event) {
      if (event.key === "Enter" || event.key === " ") {
        if (event.target.closest("a, button, form, input, select, textarea, details")) {
          return;
        }
        event.preventDefault();
        openDetails(event);
      }
    });
  });

  var url = body && body.dataset.duplicateLastUrl;
  if (!url) {
    return;
  }

  document.addEventListener("keydown", function (event) {
    if (event.key.toLowerCase() !== "d") {
      return;
    }
    if (!event.shiftKey || !(event.metaKey || event.ctrlKey)) {
      return;
    }
    event.preventDefault();
    // Opens an unsaved draft copied from the latest application.
    window.location.href = url;
  });
})();
