package email

import (
	"context"
	"fmt"
	"html"
	"sync"
	"time"
)

// Memory keeps messages in memory. It is used by tests and by local demos
// where a developer wants to read the code from a test hook instead of a
// mailbox. It must never be selected in production.
type Memory struct {
	mu   sync.Mutex
	sent []Message
	fail error
}

func NewMemory() *Memory { return &Memory{} }

func (m *Memory) Name() string { return "memory" }

func (m *Memory) Send(_ context.Context, msg Message) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.fail != nil {
		return m.fail
	}
	m.sent = append(m.sent, msg)
	return nil
}

// FailWith makes the next and subsequent sends fail. Tests use it to exercise
// the delivery-failure path without a broken SMTP server.
func (m *Memory) FailWith(err error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.fail = err
}

func (m *Memory) Messages() []Message {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]Message, len(m.sent))
	copy(out, m.sent)
	return out
}

func (m *Memory) Last() (Message, bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if len(m.sent) == 0 {
		return Message{}, false
	}
	return m.sent[len(m.sent)-1], true
}

func (m *Memory) Reset() {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.sent = nil
	m.fail = nil
}

// --- templates -------------------------------------------------------------

const brand = "NEXUS"

func layout(title, body string) string {
	return `<!doctype html><html lang="ru"><body style="margin:0;padding:0;background:#f4f5fa;font-family:-apple-system,Segoe UI,Roboto,Helvetica,Arial,sans-serif;color:#14161c">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f4f5fa;padding:32px 16px">
<tr><td align="center">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:520px;background:#ffffff;border-radius:20px;padding:32px">
<tr><td>
<div style="font-size:13px;letter-spacing:2px;color:#6b7280;text-transform:uppercase">` + brand + `</div>
<h1 style="font-size:22px;line-height:1.3;margin:14px 0 12px">` + html.EscapeString(title) + `</h1>
<div style="font-size:15px;line-height:1.6;color:#374151">` + body + `</div>
<hr style="border:none;border-top:1px solid #e5e7eb;margin:28px 0 16px">
<p style="font-size:12px;line-height:1.5;color:#9ca3af;margin:0">Это письмо отправлено автоматически. Отвечать на него не нужно.</p>
</td></tr></table>
</td></tr></table></body></html>`
}

func codeBlock(code string) string {
	return `<div style="margin:22px 0;padding:18px 20px;background:#f4f5fa;border-radius:14px;text-align:center">
<span style="font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:32px;letter-spacing:8px;font-weight:600;color:#14161c">` + html.EscapeString(code) + `</span>
</div>`
}

// OTP is the verification letter. The code is in the body only: not in the
// subject (mail servers log subjects), not in a link (link scanners burn
// one-time codes), and not in the HTML alt text.
func OTP(to, code string, ttl time.Duration) Message {
	minutes := int(ttl.Minutes())
	if minutes < 1 {
		minutes = 1
	}
	text := fmt.Sprintf(`Код подтверждения: %s

Он действует %d минут. Введите его в приложении NEXUS.

Если вы не регистрировались, просто удалите это письмо: без кода никто не сможет создать аккаунт.`, code, minutes)
	body := `<p>Введите этот код в приложении:</p>` + codeBlock(code) +
		fmt.Sprintf(`<p>Код действует <b>%d минут</b>. Если вы не регистрировались, просто удалите письмо — без кода никто не сможет создать аккаунт.</p>`, minutes)
	return Message{
		To:      to,
		Subject: "Код подтверждения NEXUS",
		Text:    text,
		HTML:    layout("Подтвердите email", body),
		Kind:    "otp",
	}
}

// ExistingAccount is sent when someone tries to register an address that
// already belongs to an account. The HTTP response is identical to the normal
// one, so the caller learns nothing; the mailbox owner learns everything.
func ExistingAccount(to string) Message {
	text := `Кто-то пытался создать новый аккаунт NEXUS с этим адресом.

Адрес уже привязан к аккаунту. Если это были вы, войдите в приложение или восстановите доступ по ключу восстановления. Если нет — ничего делать не нужно, аккаунт не изменился.`
	return Message{
		To:      to,
		Subject: "Аккаунт NEXUS уже существует",
		Text:    text,
		HTML:    layout("Аккаунт уже существует", `<p>`+html.EscapeString(text)+`</p>`),
		Kind:    "notice",
	}
}

// AddressUnavailable is sent when an address was released by a suspended
// account and cannot be reused yet. It says why, because a silent refusal is
// indistinguishable from a broken product.
func AddressUnavailable(to string) Message {
	text := `Этот адрес недавно был привязан к аккаунту, который ограничен за нарушение правил, поэтому сейчас нельзя создать с ним новый аккаунт.

Если вы считаете это ошибкой, подайте апелляцию в приложении NEXUS или ответьте на письмо поддержки.`
	return Message{
		To:      to,
		Subject: "Адрес временно недоступен",
		Text:    text,
		HTML:    layout("Адрес временно недоступен", `<p>`+html.EscapeString(text)+`</p>`),
		Kind:    "notice",
	}
}

// EmailChangeRequested goes to the old address as soon as a change is asked
// for. If the owner did not ask, this is the warning that matters.
func EmailChangeRequested(to, maskedNew string) Message {
	text := fmt.Sprintf(`Запрошена смена email в аккаунте NEXUS на адрес %s.

Если это были вы, ничего делать не нужно: код подтверждения отправлен на новый адрес.

Если это не вы, войдите в приложение и перевыпустите ключ восстановления, а также проверьте устройства в настройках.`, maskedNew)
	return Message{
		To:      to,
		Subject: "Запрошена смена email",
		Text:    text,
		HTML:    layout("Запрошена смена email", `<p>`+html.EscapeString(text)+`</p>`),
		Kind:    "security",
	}
}

// EmailChangedNotice goes to the old address after the change is complete.
func EmailChangedNotice(to, maskedNew string) Message {
	text := fmt.Sprintf(`Email аккаунта NEXUS изменён на %s. Этот адрес больше не привязан к аккаунту.

Если это были не вы, немедленно войдите в приложение, проверьте устройства и перевыпустите ключ восстановления.`, maskedNew)
	return Message{
		To:      to,
		Subject: "Email аккаунта изменён",
		Text:    text,
		HTML:    layout("Email изменён", `<p>`+html.EscapeString(text)+`</p>`),
		Kind:    "security",
	}
}

// EmailChangedConfirmed goes to the new address after the change is complete.
func EmailChangedConfirmed(to string) Message {
	text := `Этот адрес теперь привязан к аккаунту NEXUS и подтверждён.

Если вы не меняли email, войдите в приложение и проверьте настройки безопасности.`
	return Message{
		To:      to,
		Subject: "Email подтверждён",
		Text:    text,
		HTML:    layout("Email подтверждён", `<p>`+html.EscapeString(text)+`</p>`),
		Kind:    "security",
	}
}
