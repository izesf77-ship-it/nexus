package email

import (
	"context"
	"fmt"
	"strings"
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

// --- plain text ------------------------------------------------------------

// textLetter mirrors the HTML letter. Every message carries one: a client that
// shows only text/plain must still deliver the code and the warning, not a
// blank page.
func textLetter(l letter) string {
	var b strings.Builder
	b.WriteString("NEXUS\n")
	b.WriteString(strings.Repeat("─", 34) + "\n\n")
	b.WriteString(strings.ToUpper(l.title) + "\n\n")
	for _, p := range l.intro {
		b.WriteString(p + "\n\n")
	}
	if l.code != "" {
		label := l.codeLabel
		if label == "" {
			label = "Ваш код"
		}
		b.WriteString(strings.ToUpper(label) + "\n")
		b.WriteString("    " + l.code + "\n")
		if l.codeNote != "" {
			b.WriteString("\n" + l.codeNote + "\n")
		}
		b.WriteString("\n")
	}
	if len(l.details) > 0 {
		wrote := false
		for _, d := range l.details {
			if strings.TrimSpace(d.Value) == "" {
				continue
			}
			if !wrote {
				b.WriteString("\n")
				wrote = true
			}
			b.WriteString(d.Label + ": " + d.Value + "\n")
		}
		if wrote {
			b.WriteString("\n")
		}
	}
	if l.warning != "" {
		b.WriteString("Важно: " + l.warning + "\n\n")
	}
	for _, p := range l.outro {
		b.WriteString(p + "\n\n")
	}
	if l.footnote != "" {
		b.WriteString(l.footnote + "\n\n")
	}
	b.WriteString(strings.Repeat("─", 34) + "\n")
	b.WriteString("NEXUS — приватный мессенджер.\n")
	b.WriteString("Это письмо отправлено автоматически, отвечать на него не нужно.\n")
	return b.String()
}

func message(to, subject, kind string, l letter) Message {
	return Message{
		To:      to,
		Subject: subject,
		Text:    textLetter(l),
		HTML:    layout(l, body(l)),
		Kind:    kind,
	}
}

// --- letters ---------------------------------------------------------------

// OTP is the verification letter. The code is in the body only: not in the
// subject (mail servers log subjects), not in a link (link scanners burn
// one-time codes), and not in the HTML alt text.
func OTP(to, code string, ttl time.Duration) Message {
	minutes := int(ttl.Minutes())
	if minutes < 1 {
		minutes = 1
	}
	valid := fmt.Sprintf("Код действует %d минут.", minutes)
	return message(to, "Код подтверждения NEXUS", "otp", letter{
		title:     "Подтвердите адрес электронной почты",
		preheader: fmt.Sprintf("Код действует %d минут. Никому его не сообщайте.", minutes),
		eyebrow:   "Подтверждение почты",
		intro: []string{
			"Добро пожаловать в NEXUS!",
			"Введите код ниже в приложении, чтобы подтвердить адрес и завершить создание аккаунта.",
		},
		code:      code,
		codeLabel: "Ваш код",
		codeNote:  valid,
		warning: "Никому не сообщайте этот код, включая людей, представляющихся сотрудниками NEXUS. " +
			"Сотрудники NEXUS никогда не спрашивают код.",
		outro: []string{
			"Если вы не создавали аккаунт NEXUS, просто проигнорируйте это письмо — без кода никто не сможет его создать.",
		},
		footnote: "Запросили новый код? Действует только последний: предыдущий перестаёт работать.",
	})
}

// ResentOTP is the same letter after an explicit "send again". The wording
// says so, because an identical letter arriving twice looks like a bug.
func ResentOTP(to, code string, ttl time.Duration) Message {
	minutes := int(ttl.Minutes())
	if minutes < 1 {
		minutes = 1
	}
	msg := OTP(to, code, ttl)
	msg.Kind = "otp"
	l := letter{
		title:     "Новый код подтверждения",
		preheader: fmt.Sprintf("Прежний код больше не действует. Новый — %d минут.", minutes),
		eyebrow:   "Подтверждение почты",
		intro: []string{
			"Мы отправили новый код по вашему запросу.",
			"Введите его в приложении NEXUS. Прежний код больше не действует.",
		},
		code:      code,
		codeLabel: "Новый код",
		codeNote:  fmt.Sprintf("Код действует %d минут.", minutes),
		warning: "Никому не сообщайте этот код, включая людей, представляющихся сотрудниками NEXUS. " +
			"Сотрудники NEXUS никогда не спрашивают код.",
		outro: []string{
			"Если вы не запрашивали новый код, просто проигнорируйте письмо: без него войти нельзя.",
		},
	}
	msg.Subject = "Новый код подтверждения NEXUS"
	msg.Text = textLetter(l)
	msg.HTML = layout(l, body(l))
	return msg
}

// Welcome is sent once, after the account exists. It repeats nothing secret:
// the recovery key was shown in the app and must never travel by mail.
func Welcome(to, username string, createdAt time.Time) Message {
	return message(to, "Аккаунт NEXUS создан", "welcome", letter{
		title:     "Аккаунт создан",
		preheader: "Почта подтверждена. Ключ восстановления — единственный способ вернуть доступ.",
		eyebrow:   "Добро пожаловать",
		intro: []string{
			"Адрес " + to + " подтверждён, аккаунт NEXUS готов к работе.",
			"Пароля нет: вход подтверждает ключ восстановления, который приложение показало при регистрации. " +
				"Храните его отдельно от телефона — без ключа восстановить переписку невозможно.",
		},
		details: []detail{
			{Label: "Аккаунт", Value: "@" + username},
			{Label: "Почта", Value: to},
			{Label: "Создан", Value: formatMoment(createdAt)},
		},
		warning: "NEXUS никогда не просит ключ восстановления в переписке, по телефону или в письме. " +
			"Если кто-то просит — это не NEXUS.",
		outro: []string{
			"Теперь можно писать сообщения: они шифруются на устройстве, сервер видит только шифротекст.",
		},
	})
}

// NewDevice is the "new sign-in" warning. It only ever contains facts the
// server observed: the device name the client reported, the platform, the
// approximate location from GeoIP when a database is configured, and the time.
func NewDevice(to, deviceName, platform, location string, at time.Time) Message {
	return message(to, "Новый вход в NEXUS", "security", letter{
		title:     "Новый вход в аккаунт",
		preheader: "Если это были не вы, завершите сеанс и перевыпустите ключ восстановления.",
		eyebrow:   "Безопасность",
		intro: []string{
			"В ваш аккаунт NEXUS выполнен вход с нового устройства.",
		},
		details: []detail{
			{Label: "Устройство", Value: deviceName},
			{Label: "Система", Value: platform},
			{Label: "Местоположение", Value: location},
			{Label: "Время", Value: formatMoment(at)},
		},
		warning: "Если это были не вы, немедленно откройте NEXUS → Настройки → Устройства, " +
			"завершите незнакомый сеанс и перевыпустите ключ восстановления.",
		outro: []string{
			"Это письмо отправлено, потому что вход произошёл с устройства, которого раньше не было в аккаунте.",
		},
	})
}

// SessionEnded is sent when a device is revoked on purpose.
func SessionEnded(to, deviceName string, at time.Time) Message {
	return message(to, "Сеанс NEXUS завершён", "security", letter{
		title:     "Устройство отключено",
		preheader: "Один из сеансов аккаунта завершён.",
		eyebrow:   "Безопасность",
		intro: []string{
			"Сеанс NEXUS на устройстве ниже завершён, и его доступ к аккаунту отозван.",
		},
		details: []detail{
			{Label: "Устройство", Value: deviceName},
			{Label: "Время", Value: formatMoment(at)},
		},
		warning: "Если вы не завершали этот сеанс, смените ключ восстановления и проверьте остальные устройства.",
	})
}

// SecurityChanged covers a deliberate change to account security: a rotated
// recovery key, a new email, a changed sign-in rule.
func SecurityChanged(to, what string, at time.Time) Message {
	return message(to, "Параметры безопасности NEXUS изменены", "security", letter{
		title:     "Параметры безопасности изменены",
		preheader: "Если вы этого не делали, проверьте устройства и перевыпустите ключ.",
		eyebrow:   "Безопасность",
		intro: []string{
			"В аккаунте NEXUS изменился параметр, который защищает доступ к переписке.",
		},
		details: []detail{
			{Label: "Что изменилось", Value: what},
			{Label: "Время", Value: formatMoment(at)},
		},
		warning: "Если это были не вы, немедленно завершите все сеансы и перевыпустите ключ восстановления.",
	})
}

// AccountRecovered is sent when access is restored with a recovery key from a
// device that did not have the account key before.
func AccountRecovered(to, deviceName, location string, at time.Time) Message {
	return message(to, "Доступ к аккаунту NEXUS восстановлен", "security", letter{
		title:     "Аккаунт восстановлен",
		preheader: "Доступ восстановлен по ключу восстановления.",
		eyebrow:   "Безопасность",
		intro: []string{
			"Доступ к аккаунту NEXUS восстановлен с помощью ключа восстановления. " +
				"На устройстве ниже создан новый сеанс.",
		},
		details: []detail{
			{Label: "Устройство", Value: deviceName},
			{Label: "Местоположение", Value: location},
			{Label: "Время", Value: formatMoment(at)},
		},
		warning: "Если вы не восстанавливали доступ, значит ключ восстановления попал к другому человеку. " +
			"Смените ключ и проверьте устройства.",
	})
}

// ExistingAccount is sent when someone tries to register an address that
// already belongs to an account. The HTTP response is identical to the normal
// one, so the caller learns nothing; the mailbox owner learns everything.
func ExistingAccount(to string) Message {
	return message(to, "Аккаунт NEXUS уже существует", "notice", letter{
		title:     "Аккаунт уже существует",
		preheader: "Кто-то пытался зарегистрировать этот адрес в NEXUS.",
		eyebrow:   "Регистрация",
		intro: []string{
			"Кто-то пытался создать новый аккаунт NEXUS с этим адресом.",
			"Адрес уже привязан к аккаунту, поэтому новый создан не был. Если это были вы — войдите в приложение " +
				"или восстановите доступ по ключу восстановления.",
		},
		outro: []string{
			"Если это были не вы, ничего делать не нужно: аккаунт не изменился, и код никому не отправлялся.",
		},
	})
}

// AddressUnavailable is sent when an address was released by a suspended
// account and cannot be reused yet. It says why, because a silent refusal is
// indistinguishable from a broken product.
func AddressUnavailable(to string) Message {
	return message(to, "Адрес временно недоступен", "notice", letter{
		title:     "Адрес временно недоступен",
		preheader: "С этим адресом пока нельзя создать аккаунт NEXUS.",
		eyebrow:   "Регистрация",
		intro: []string{
			"Этот адрес недавно был привязан к аккаунту, который ограничен за нарушение правил, " +
				"поэтому сейчас нельзя создать с ним новый аккаунт.",
		},
		outro: []string{
			"Если вы считаете это ошибкой, подайте апелляцию в приложении NEXUS.",
		},
	})
}

// EmailChangeRequested goes to the old address as soon as a change is asked
// for. If the owner did not ask, this is the warning that matters.
func EmailChangeRequested(to, maskedNew string) Message {
	return message(to, "Запрошена смена email", "security", letter{
		title:     "Запрошена смена почты",
		preheader: "Код подтверждения отправлен на новый адрес.",
		eyebrow:   "Безопасность",
		intro: []string{
			"Запрошена смена адреса электронной почты аккаунта NEXUS на " + maskedNew + ".",
			"Если это были вы, ничего делать не нужно: код подтверждения уже отправлен на новый адрес.",
		},
		warning: "Если это не вы, войдите в приложение, проверьте устройства и перевыпустите ключ восстановления. " +
			"Пока код не введён, адрес не изменится.",
	})
}

// EmailChangedNotice goes to the old address after the change is complete.
func EmailChangedNotice(to, maskedNew string) Message {
	return message(to, "Email аккаунта изменён", "security", letter{
		title:     "Почта аккаунта изменена",
		preheader: "Этот адрес больше не привязан к аккаунту.",
		eyebrow:   "Безопасность",
		intro: []string{
			"Адрес электронной почты аккаунта NEXUS изменён на " + maskedNew + ".",
			"Этот адрес больше не привязан к аккаунту и не сможет восстановить доступ.",
		},
		warning: "Если это были не вы, немедленно войдите в приложение, проверьте устройства и перевыпустите ключ восстановления.",
	})
}

// EmailChangedConfirmed goes to the new address after the change is complete.
func EmailChangedConfirmed(to string) Message {
	return message(to, "Email подтверждён", "security", letter{
		title:     "Почта подтверждена",
		preheader: "Адрес привязан к аккаунту NEXUS.",
		eyebrow:   "Безопасность",
		intro: []string{
			"Этот адрес теперь привязан к аккаунту NEXUS и подтверждён.",
			"На него будут приходить коды входа и предупреждения безопасности.",
		},
		warning: "Если вы не меняли почту, войдите в приложение и проверьте настройки безопасности.",
	})
}

// formatMoment renders a timestamp the way a person reads it, in the server's
// timezone. The server runs in UTC, so the letter says UTC explicitly rather
// than pretending to know the reader's zone.
func formatMoment(t time.Time) string {
	if t.IsZero() {
		return ""
	}
	months := [...]string{"января", "февраля", "марта", "апреля", "мая", "июня",
		"июля", "августа", "сентября", "октября", "ноября", "декабря"}
	t = t.UTC()
	return fmt.Sprintf("%d %s, %02d:%02d UTC", t.Day(), months[int(t.Month())-1], t.Hour(), t.Minute())
}
