package email

import (
	"html"
	"strings"
)

// The email design system.
//
// One layout, one palette, one set of components — every letter NEXUS sends is
// assembled from these pieces, so a change to the brand is a change in one
// file. The result is deliberately plain HTML: tables for structure, inline
// CSS for anything that matters, one media query for phones, no JavaScript,
// no external stylesheet, no web font, no remote image. A mail client that
// blocks everything still shows the whole letter, because the logo is a glyph
// and the code is text.
//
// The letter is dark in every client. That is a design decision, not an
// accident: a dark card on a dark page survives Gmail's and Outlook's forced
// dark modes without being inverted into an unreadable mess, and it matches
// the app the letter is asking you to open.

const (
	colPage       = "#07090D"
	colCard       = "#101319"
	colCardAlt    = "#151922"
	colBorder     = "#232936"
	colBorderSoft = "#1C2230"
	colText       = "#F2F3F8"
	colTextSoft   = "#A8AFBE"
	colTextMuted  = "#6F7787"
	colAccent     = "#5B5BF0"
	colAccent2    = "#8B5CF6"
	colAccentInk  = "#B9BAFF"
	colWarn       = "#E8B264"
	colWarnBg     = "#1B1710"
	colWarnText   = "#D9C49C"
	colOk         = "#4ADE80"

	fontUI   = "-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif"
	fontMono = "'SF Mono',SFMono-Regular,Menlo,Consolas,'Courier New',monospace"
)

// letter is everything a template may vary. The rest is the design system.
type letter struct {
	title     string
	preheader string
	eyebrow   string
	intro     []string
	code      string
	codeLabel string
	codeNote  string
	details   []detail
	warning   string
	outro     []string
	footnote  string
}

type detail struct {
	Label string
	Value string
}

// layout wraps content in the page, the card and the footer.
func layout(l letter, content string) string {
	var b strings.Builder
	b.WriteString(`<!doctype html><html lang="ru"><head>`)
	b.WriteString(`<meta charset="utf-8">`)
	b.WriteString(`<meta name="viewport" content="width=device-width,initial-scale=1">`)
	b.WriteString(`<meta name="x-apple-disable-message-reformatting">`)
	b.WriteString(`<meta name="color-scheme" content="dark">`)
	b.WriteString(`<meta name="supported-color-schemes" content="dark">`)
	b.WriteString(`<meta name="format-detection" content="telephone=no,address=no,email=no,date=no,url=no">`)
	b.WriteString(`<title>` + html.EscapeString(l.title) + `</title>`)
	b.WriteString(`<!--[if mso]><style>body,table,td,p,div,span{font-family:Arial,Helvetica,sans-serif !important;}</style><![endif]-->`)
	// A phone gives the card 20px less on each side. Without this the 30px
	// padding eats the width the six digits need, and Gmail on a 360px screen
	// is the most likely place a code is read. Outlook ignores the query and
	// keeps the desktop values, which is exactly what it should do.
	b.WriteString(`<style>` +
		`@media only screen and (max-width:480px){` +
		`.nx-shell{padding:22px 10px 30px 10px !important;}` +
		`.nx-card{padding:24px 20px 22px 20px !important;border-radius:18px !important;}` +
		`.nx-h1{font-size:23px !important;letter-spacing:-0.2px !important;}` +
		`.nx-code{font-size:30px !important;letter-spacing:8px !important;padding-left:8px !important;}` +
		`.nx-p{font-size:14.5px !important;}` +
		`}` +
		`</style>`)
	b.WriteString(`</head>`)
	b.WriteString(`<body style="margin:0;padding:0;background-color:` + colPage + `;` +
		`-webkit-font-smoothing:antialiased;-webkit-text-size-adjust:100%;-ms-text-size-adjust:100%;">`)

	// Preheader: the line the inbox shows next to the subject. Hidden in the
	// body, so it must not contain anything the subject may not contain.
	if l.preheader != "" {
		b.WriteString(`<div style="display:none;font-size:1px;line-height:1px;max-height:0;max-width:0;` +
			`opacity:0;overflow:hidden;mso-hide:all;">` + html.EscapeString(l.preheader))
		b.WriteString(strings.Repeat("&#847;&zwnj;&nbsp;", 12))
		b.WriteString(`</div>`)
	}

	b.WriteString(`<table role="presentation" width="100%" border="0" cellpadding="0" cellspacing="0" ` +
		`bgcolor="` + colPage + `" style="background-color:` + colPage + `;">`)
	b.WriteString(`<tr><td align="center" class="nx-shell" style="padding:34px 14px 40px 14px;">`)
	// Word (Outlook 2007–2019) has no max-width. Without the conditional
	// wrapper it stretches the letter across the whole reading pane; with it,
	// Outlook gets a real 560px table and every other client ignores the
	// comment and keeps the responsive one.
	b.WriteString(`<!--[if mso]><table role="presentation" width="560" border="0" cellpadding="0" cellspacing="0"><tr><td><![endif]-->`)
	b.WriteString(`<table role="presentation" width="100%" border="0" cellpadding="0" cellspacing="0" ` +
		`style="width:100%;max-width:560px;">`)

	// Brand row
	b.WriteString(`<tr><td style="padding:0 2px 20px 2px;">` + brandRow() + `</td></tr>`)

	// Card
	b.WriteString(`<tr><td class="nx-card" bgcolor="` + colCard + `" style="background-color:` + colCard + `;` +
		`border:1px solid ` + colBorder + `;border-radius:22px;padding:32px 30px 30px 30px;">`)
	b.WriteString(content)
	b.WriteString(`</td></tr>`)

	// Footer
	b.WriteString(`<tr><td style="padding:22px 8px 0 8px;">` + footer(l.footnote) + `</td></tr>`)
	b.WriteString(`</table>`)
	b.WriteString(`<!--[if mso]></td></tr></table><![endif]-->`)
	b.WriteString(`</td></tr></table></body></html>`)
	return b.String()
}

// brandRow is the logo: a gradient tile with the NEXUS triangle, then the
// wordmark. Both are text, so a client that blocks images shows the same mark.
func brandRow() string {
	return `<table role="presentation" border="0" cellpadding="0" cellspacing="0"><tr>` +
		`<td width="34" height="34" align="center" valign="middle" bgcolor="` + colAccent + `" ` +
		`style="width:34px;height:34px;background-color:` + colAccent + `;` +
		`background-image:linear-gradient(140deg,` + colAccent + ` 0%,` + colAccent2 + ` 100%);` +
		`border-radius:10px;font-family:` + fontUI + `;font-size:17px;line-height:17px;color:#FFFFFF;">` +
		`&#9651;</td>` +
		`<td style="padding-left:11px;font-family:` + fontUI + `;font-size:13px;line-height:34px;` +
		`letter-spacing:3.4px;font-weight:600;color:` + colText + `;">NEXUS</td>` +
		`</tr></table>`
}

func footer(note string) string {
	var b strings.Builder
	b.WriteString(`<table role="presentation" width="100%" border="0" cellpadding="0" cellspacing="0"><tr><td ` +
		`style="border-top:1px solid ` + colBorderSoft + `;padding:18px 2px 0 2px;font-family:` + fontUI + `;">`)
	b.WriteString(`<div style="font-size:12px;line-height:1.6;color:` + colTextMuted + `;">` +
		`NEXUS — приватный мессенджер. Это письмо отправлено автоматически, отвечать на него не нужно.</div>`)
	if note != "" {
		b.WriteString(`<div style="font-size:12px;line-height:1.6;color:` + colTextMuted + `;padding-top:6px;">` +
			html.EscapeString(note) + `</div>`)
	}
	b.WriteString(`<div style="font-size:11px;line-height:1.6;color:#4E5563;padding-top:12px;">` +
		`NEXUS · защищённые сообщения</div>`)
	b.WriteString(`</td></tr></table>`)
	return b.String()
}

// --- components ------------------------------------------------------------

func eyebrow(text string) string {
	if text == "" {
		return ""
	}
	return `<div style="font-family:` + fontUI + `;font-size:10.5px;line-height:1.4;letter-spacing:2.2px;` +
		`text-transform:uppercase;color:` + colAccentInk + `;padding-bottom:12px;">` +
		html.EscapeString(text) + `</div>`
}

func heading(text string) string {
	return `<h1 class="nx-h1" style="margin:0;padding:0;font-family:` + fontUI + `;font-size:26px;line-height:1.28;` +
		`font-weight:700;letter-spacing:-0.3px;color:` + colText + `;">` + html.EscapeString(text) + `</h1>`
}

func paragraphs(items []string) string {
	var b strings.Builder
	for i, p := range items {
		top := 0
		if i == 0 {
			top = 14
		} else {
			top = 12
		}
		b.WriteString(`<p class="nx-p" style="margin:` + itoa(top) + `px 0 0 0;font-family:` + fontUI + `;font-size:15px;` +
			`line-height:1.65;color:` + colTextSoft + `;">` + html.EscapeString(p) + `</p>`)
	}
	return b.String()
}

// codeCard is the visual centre of the verification letter: the one thing the
// eye must find in under a second, on a phone, in a notification preview.
func codeCard(code, label, note string) string {
	if label == "" {
		label = "Ваш код"
	}
	var b strings.Builder
	b.WriteString(`<table role="presentation" width="100%" border="0" cellpadding="0" cellspacing="0" ` +
		`bgcolor="` + colCardAlt + `" style="margin-top:24px;background-color:` + colCardAlt + `;` +
		`border:1px solid #2C3446;border-radius:18px;">`)
	b.WriteString(`<tr><td align="center" style="padding:20px 14px 22px 14px;">`)
	b.WriteString(`<div style="font-family:` + fontUI + `;font-size:10.5px;line-height:1.4;letter-spacing:2.6px;` +
		`text-transform:uppercase;color:` + colTextMuted + `;">` + html.EscapeString(label) + `</div>`)
	// The trailing letter-spacing of the last digit is compensated with
	// padding-left, so the code is optically centred rather than shifted.
	b.WriteString(`<div class="nx-code" style="padding:12px 0 0 10px;font-family:` + fontMono + `;font-size:36px;line-height:1.1;` +
		`font-weight:600;letter-spacing:10px;color:#FFFFFF;">` + html.EscapeString(code) + `</div>`)
	if note != "" {
		b.WriteString(`<div style="padding:14px 0 0 0;font-family:` + fontUI + `;font-size:12.5px;line-height:1.5;` +
			`color:` + colTextMuted + `;">` + html.EscapeString(note) + `</div>`)
	}
	b.WriteString(`</td></tr></table>`)
	return b.String()
}

// detailCard lists facts the server actually knows. A row with an empty value
// is never rendered: an invented city is worse than a missing line.
func detailCard(title string, rows []detail) string {
	kept := make([]detail, 0, len(rows))
	for _, r := range rows {
		if strings.TrimSpace(r.Value) != "" {
			kept = append(kept, r)
		}
	}
	if len(kept) == 0 {
		return ""
	}
	var b strings.Builder
	b.WriteString(`<table role="presentation" width="100%" border="0" cellpadding="0" cellspacing="0" ` +
		`bgcolor="` + colCardAlt + `" style="margin-top:22px;background-color:` + colCardAlt + `;` +
		`border:1px solid ` + colBorderSoft + `;border-radius:16px;">`)
	if title != "" {
		b.WriteString(`<tr><td style="padding:15px 18px 2px 18px;font-family:` + fontUI + `;font-size:10.5px;` +
			`line-height:1.4;letter-spacing:1.8px;text-transform:uppercase;color:` + colTextMuted + `;">` +
			html.EscapeString(title) + `</td></tr>`)
	}
	b.WriteString(`<tr><td style="padding:6px 18px 14px 18px;">`)
	b.WriteString(`<table role="presentation" width="100%" border="0" cellpadding="0" cellspacing="0">`)
	for i, r := range kept {
		if i > 0 {
			b.WriteString(`<tr><td colspan="2" style="padding:0;height:1px;line-height:1px;font-size:0;` +
				`border-top:1px solid #1F2532;">&nbsp;</td></tr>`)
		}
		b.WriteString(`<tr>` +
			`<td width="40%" valign="top" style="padding:9px 10px 9px 0;font-family:` + fontUI + `;font-size:13px;` +
			`line-height:1.45;color:` + colTextMuted + `;">` + html.EscapeString(r.Label) + `</td>` +
			`<td valign="top" style="padding:9px 0;font-family:` + fontUI + `;font-size:13.5px;line-height:1.45;` +
			`color:` + colText + `;font-weight:500;">` + html.EscapeString(r.Value) + `</td>` +
			`</tr>`)
	}
	b.WriteString(`</table></td></tr></table>`)
	return b.String()
}

func warningBox(text string) string {
	if strings.TrimSpace(text) == "" {
		return ""
	}
	return `<table role="presentation" width="100%" border="0" cellpadding="0" cellspacing="0" ` +
		`bgcolor="` + colWarnBg + `" style="margin-top:22px;background-color:` + colWarnBg + `;` +
		`border-left:2px solid ` + colWarn + `;border-radius:6px;">` +
		`<tr><td style="padding:13px 15px;font-family:` + fontUI + `;font-size:13px;line-height:1.6;` +
		`color:` + colWarnText + `;">` + html.EscapeString(text) + `</td></tr></table>`
}

// body assembles the card content in the order every letter follows:
// eyebrow, title, intro, the one card that matters, details, warning, outro.
func body(l letter) string {
	var b strings.Builder
	b.WriteString(eyebrow(l.eyebrow))
	b.WriteString(heading(l.title))
	b.WriteString(paragraphs(l.intro))
	if l.code != "" {
		b.WriteString(codeCard(l.code, l.codeLabel, l.codeNote))
	}
	b.WriteString(detailCard("", l.details))
	b.WriteString(warningBox(l.warning))
	b.WriteString(paragraphs(l.outro))
	return b.String()
}

func itoa(n int) string {
	if n == 0 {
		return "0"
	}
	var buf [8]byte
	i := len(buf)
	for n > 0 {
		i--
		buf[i] = byte('0' + n%10)
		n /= 10
	}
	return string(buf[i:])
}
