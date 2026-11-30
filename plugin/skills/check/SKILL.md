---
name: check
description: Check a web page or a local web app in the Wink browser and report what is broken, covering console errors, failed requests, the phone layout and dark mode, and optionally keep a flow as a Playwright test. Use when the user runs /wink-browser:check, or asks to check, smoke-test, sanity-check or QA a page or their web app with Wink.
compatibility: Needs the Wink MCP server, which runs where Claude runs on the user's Mac (Claude Code, or Cowork in the desktop app).
---

# Check a page in Wink

A quick, honest pass over one page or one flow: does it load, does anything fail, does it hold up on a phone. The user gets findings with evidence, not a tour.

If Wink's browser tools aren't available, follow "If the tools aren't there" in the browse skill and stop.

## 1. Know what to check

Take the URL from the user's message. If they said "my app" or gave none, look for the dev server's address in the project (the dev script in `package.json`, a README, a port already mentioned in the conversation). Ask if it isn't clear. Don't guess a production URL.

If they named a flow ("sign up", "checkout"), check that flow. Otherwise check the page itself.

## 2. Load it and listen

1. `tab_open` the URL.
2. `console_logs` with `level: "error"`.
3. `network_requests` with `filter: "failed"`. For each failure that matters, call `network_requests` again with `url` set to part of its address, to read the status and the response body.
4. `snapshot` with `viewport_only: true`, to see what the page offers.

## 3. Walk the flow, if there is one

Use `fill_form` and `click`, or one `batch` when the steps are plain. Use made-up test data, and never real personal details or payment details. Read the Changes after each step: a notice, an error text or a new URL tells you whether it worked. `verify` the outcome the user would expect.

On localhost you may act freely. Elsewhere Wink asks the user before anything that sends, buys or deletes. If it refuses, stop and say so.

## 4. Look at it small and dark

1. `emulate` with `device: "iphone"`, then `screenshot`. Look for content cut off or overlapping, text too small to read, controls too small or too close to tap, and sideways scrolling.
2. `emulate` with `color_scheme: "dark"` and `screenshot` again, but only if the page has a dark mode. Look for unreadable text and images that glare.
3. `emulate` with `reset: true`.

## 5. Report

Lead with what is broken, most serious first. For each finding give the evidence: the console message, the request with its status, or what the screenshot shows. Then one line on what you checked and found fine. Keep it short.

If you are in the app's repository and the cause is visible in the code, point at the file and offer to fix it. Don't change code unasked.

If the flow worked and the user wants to keep it, call `export_test` with a name and the same expectations you verified, and save the Playwright test next to the project's other tests.
