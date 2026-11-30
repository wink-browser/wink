# Wink recipes

Worked examples for Wink's tools. Arguments are shown as JSON. `tab_id` is optional everywhere: it defaults to your last tab.

## Read one fact from a page

Two calls, no snapshot.

```json
{"tool": "tab_open", "arguments": {"url": "https://example.com/pricing"}}
{"tool": "read_page", "arguments": {"match": "per month"}}
```

`read_page` with `match` returns only the paragraphs, list items and table rows that mention it.

## Find a control and use it

`find` answers with refs. Act on the ref and read the Changes that come back.

```json
{"tool": "find", "arguments": {"text": "Add to cart"}}
{"tool": "click", "arguments": {"ref": "e14"}}
```

The reply to `click` lists what changed, for example a notice "Added to cart" and `text: "Cart (1)"`. There is no need to look at the page again.

## Fill in a form

One `snapshot` to get the refs, one `fill_form` for every field, one `click`.

```json
{"tool": "fill_form", "arguments": {"fields": [
  {"ref": "e3", "value": "Ada Lovelace"},
  {"ref": "e4", "value": "ada@example.com"},
  {"ref": "e6", "value": "Pro"},
  {"ref": "e8", "value": "true"}
]}}
```

`value` is text for text fields, an option for selects, and `true` or `false` for checkboxes, radios and switches.

## A whole flow in one call

When you know the page (your own app, or a site whose labels you have seen), skip the lookups and target by label, selector or visible text.

```json
{"tool": "batch", "arguments": {
  "url": "http://localhost:3000/login",
  "steps": [
    {"action": "type", "label": "Email", "text": "test@example.com"},
    {"action": "type", "label": "Password", "text": "a-test-password", "submit": true},
    {"action": "wait_for", "text": "Dashboard"},
    {"action": "click", "text": "New project"},
    {"action": "type", "selector": "input[name=title]", "text": "Tidepool"},
    {"action": "click", "selector": "button:has-text(\"Create\")"},
    {"action": "read", "match": "Tidepool"}
  ]
}}
```

Each step waits for its element and for the page to settle. The batch stops at the first step that fails and says which one. Only use test accounts you were given; don't type the user's real passwords unless they told you to.

## Debug a failing request

```json
{"tool": "console_logs", "arguments": {"level": "error"}}
{"tool": "network_requests", "arguments": {"filter": "failed"}}
{"tool": "network_requests", "arguments": {"url": "/api/signup"}}
```

The third call shows that one request in full: request and response headers (cookies and authorization hidden) and both bodies.

## Try the page against a different API answer

```json
{"tool": "mock_network", "arguments": {"url": "/api/signup", "status": 500, "body": "{\"error\":\"down\"}"}}
{"tool": "click", "arguments": {"text": "Create account"}}
{"tool": "mock_network", "arguments": {"clear": true}}
```

`"offline": true` takes the tab offline, and `"block": true` fails matching requests. Mocks apply to your tab only.

## Check a phone layout and dark mode

```json
{"tool": "emulate", "arguments": {"device": "iphone", "color_scheme": "dark"}}
{"tool": "screenshot", "arguments": {}}
{"tool": "emulate", "arguments": {"reset": true}}
```

One screenshot pixel is one CSS pixel, so coordinates from the image can go straight to `click`.

## Keep what you did as a test

After walking through a flow in a tab, check the outcome and export the steps.

```json
{"tool": "verify", "arguments": {"expect": [{"text": "Welcome, Ada"}]}}
{"tool": "export_test", "arguments": {"name": "sign up", "expect": [{"text": "Welcome, Ada"}]}}
```

`export_test` returns a Playwright test in TypeScript with role-based locators. Mocks, dialogs, uploads and drags come along. Save it with your file tools, next to the project's other tests.

## Dialogs, uploads and drags

```json
{"tool": "handle_dialog", "arguments": {"accept": true}}
{"tool": "upload_file", "arguments": {"ref": "e9", "paths": ["/Users/me/project/fixtures/avatar.png"]}}
{"tool": "drag", "arguments": {"from_text": "Write report", "to_text": "Done"}}
```

A JavaScript alert, confirm or prompt in your tab waits for `handle_dialog`. Outside localhost, Wink asks the user before a file is attached.

## Record what happened

```json
{"tool": "trace", "arguments": {"action": "start"}}
{"tool": "trace", "arguments": {"action": "stop"}}
```

Between the two, every step is recorded with its result, a screenshot, the console and the network, and `stop` saves an HTML timeline in Downloads. `record` does the same for a video, and `save_pdf` saves the page.
