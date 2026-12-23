# EGX Pulse — TV board for the live stream (1920x1080)

The same board, same look, same nine columns, same live prices — but it carries
every stock traded in the session (258 on Dec 23) instead of the 119 the phone
layout fits, laid out in four column groups for a 16:9 frame.

The phone board at `egx-pulse.pages.dev/board` is not touched by any of this.

## Run it

    python3 serve.py

then open `http://127.0.0.1:8765/` in the browser that captures the stream.

## Why it needs a local server

`/api/tick`, `/api/live` and `/api/depthcache` answer only on their own origin:
they send no `Access-Control-Allow-Origin`, so a page opened from anywhere else
(file://, GitHub Pages, another Pages project) cannot read them.

Serving this folder and forwarding `/api/*` to `https://egx-pulse.pages.dev`
keeps the page same-origin with its data. `serve.py` does that; it is the only
moving part.

Redeploying the `egx-pulse` Pages project is not an option: its `/api` routes
live inside the existing deployment as a compiled worker, Cloudflare does not
hand that file back, and a deploy without it would take the live board down.

## Tuning

- `?nc=3` .. `?nc=6` — number of column groups (default 4, which gives the
  largest type: 3 groups is height-bound, 5 and 6 are width-bound and smaller).
- `?dbg=1` — writes the measured font size and row count into the page title.

Measured on 1920x1080 with 258 stocks, all nine columns:

| column groups | type size |
|---|---|
| 3 | 9.5 px |
| 4 | 11.5 px (default) |
| 5 | 9.0 px |
| 6 | 7.2 px |

For comparison the phone board at 844x390 measures 5.1 px right now (6.2 px on
Dec 23 — it moves with the width of the numbers on screen).

Dropping the two إجمالي columns is the only lever that makes the type
noticeably bigger: 258 stocks in seven columns at four groups measures 13.2 px.

## Capture

`--force-device-scale-factor=2` on the capture browser renders the page at
3840x2160 and the frame is scaled down to 1080p in the encoder, which gives
noticeably cleaner small text than capturing at 1x.

## Notes

- The top bar carries `258 سهم متداول` next to the indices so viewers can see
  the frame is the whole market.
- Names are shortened to fit one line (about 15-21 characters). Two symbols that
  share a company name (FAIT / FAITA) keep their ticker in the name.
- Stocks that did not trade today still show their last session price; the list
  is fixed at build time so rows never reflow during a stream.
