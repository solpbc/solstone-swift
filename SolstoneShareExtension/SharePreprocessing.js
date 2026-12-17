// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

var ExtensionPreprocessingJS = (function () {
  var MAX_HEADER_CHARS = 16384;
  var MAX_BODY_CHARS = 1000000;

  function readString(read) {
    try {
      var value = read();
      if (value == null) {
        return "";
      }
      return String(value).replace(/\u0000/g, "");
    } catch (_) {
      return "";
    }
  }

  function boundString(value, limit) {
    if (value.length <= limit) {
      return { value: value, truncated: false };
    }
    var end = limit;
    if (end > 0) {
      var lastCode = value.charCodeAt(end - 1);
      if (lastCode >= 0xd800 && lastCode <= 0xdbff) {
        end -= 1;
      }
    }
    return { value: value.slice(0, end), truncated: true };
  }

  function Preprocessor() {}
  Preprocessor.prototype = {
    run: function (args) {
      var rawURL = readString(function () {
        return document.URL;
      });
      var rawTitle = readString(function () {
        return document.title;
      });
      var rawSelection = readString(function () {
        return window.getSelection ? window.getSelection().toString() : "";
      });
      var rawText = "";
      if (!rawSelection.trim()) {
        rawText = readString(function () {
          return document.body ? document.body.innerText : "";
        });
      }

      var url = boundString(rawURL, MAX_HEADER_CHARS);
      var title = boundString(rawTitle, MAX_HEADER_CHARS);
      var selection = boundString(rawSelection, MAX_BODY_CHARS);
      var text = boundString(rawText, MAX_BODY_CHARS);

      args.completionFunction({
        URL: url.value,
        title: title.value,
        selection: selection.value,
        text: text.value,
        truncated: url.truncated || title.truncated || selection.truncated || text.truncated
      });
    }
  };
  return new Preprocessor();
})();
