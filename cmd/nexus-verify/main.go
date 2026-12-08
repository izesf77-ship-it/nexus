// Command nexus-verify выдаёт и отзывает галочку подтверждённого аккаунта.
//
// Почему отдельная утилита, а не эндпоинт: галочка — обещание, что за
// аккаунтом стоит проверенный человек или организация. Массовый HTTP-путь к
// ней рано или поздно превратился бы в «подтвердить всех» из админки, а
// забытый токен — в способ выдать себя за кого угодно. Здесь доступ есть
// только у того, у кого уже есть DSN базы, и каждая выдача остаётся в
// verification_grants с автором и причиной. С миграции 0018 этот же флаг
// читает лента: отдельного feed_verifications для людей больше нет, иначе
// аккаунт был бы подтверждён в одном экране и не подтверждён в другом.
//
// Примеры:
//
//	nexus-verify -grant alice -by "support" -note "редакция, договор №14"
//	nexus-verify -revoke alice -by "support" -note "договор истёк"
//	nexus-verify -list
package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

func main() {
	var (
		dsn    = flag.String("dsn", os.Getenv("DATABASE_URL"), "PostgreSQL DSN (по умолчанию DATABASE_URL)")
		grant  = flag.String("grant", "", "username аккаунта, которому выдать галочку")
		revoke = flag.String("revoke", "", "username аккаунта, у которого отозвать галочку")
		by     = flag.String("by", "", "кто выдал: имя оператора или тикет")
		note   = flag.String("note", "", "причина выдачи (остаётся в журнале)")
		list   = flag.Bool("list", false, "показать подтверждённые аккаунты")
	)
	flag.Parse()

	if *dsn == "" {
		fail("нужен -dsn или DATABASE_URL")
	}
	if !*list && *grant == "" && *revoke == "" {
		flag.Usage()
		os.Exit(2)
	}
	if (*grant != "" || *revoke != "") && strings.TrimSpace(*by) == "" {
		fail("нужен -by: журнал без автора бесполезен")
	}

	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	pool, err := pgxpool.New(ctx, *dsn)
	if err != nil {
		fail("подключение к базе: %v", err)
	}
	defer pool.Close()

	switch {
	case *list:
		if err := printList(ctx, pool); err != nil {
			fail("%v", err)
		}
	case *grant != "":
		if err := setVerified(ctx, pool, *grant, true, *by, *note); err != nil {
			fail("%v", err)
		}
		fmt.Printf("галочка выдана: @%s\n", normalize(*grant))
	case *revoke != "":
		if err := setVerified(ctx, pool, *revoke, false, *by, *note); err != nil {
			fail("%v", err)
		}
		fmt.Printf("галочка отозвана: @%s\n", normalize(*revoke))
	}
}

func normalize(username string) string {
	return strings.ToLower(strings.TrimSpace(strings.TrimPrefix(username, "@")))
}

func setVerified(ctx context.Context, pool *pgxpool.Pool, username string, value bool, by, note string) error {
	username = normalize(username)
	if username == "" {
		return fmt.Errorf("пустой username")
	}

	tx, err := pool.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)

	var id string
	var isSystem bool
	err = tx.QueryRow(ctx,
		`SELECT id, is_system FROM users WHERE lower(username) = $1`, username).
		Scan(&id, &isSystem)
	if err != nil {
		return fmt.Errorf("аккаунт @%s не найден: %w", username, err)
	}
	if isSystem {
		return fmt.Errorf("@%s — системный аккаунт, его галочка не управляется вручную", username)
	}

	if value {
		_, err = tx.Exec(ctx,
			`INSERT INTO verification_grants (user_id, granted_by, note)
			 VALUES ($1, $2, $3)
			 ON CONFLICT (user_id) WHERE revoked_at IS NULL DO NOTHING`,
			id, strings.TrimSpace(by), strings.TrimSpace(note))
		if err != nil {
			return fmt.Errorf("журнал выдачи: %w", err)
		}
		_, err = tx.Exec(ctx, `UPDATE users SET verified = true WHERE id = $1`, id)
		if err != nil {
			return fmt.Errorf("выдача галочки: %w", err)
		}
	} else {
		_, err = tx.Exec(ctx,
			`UPDATE verification_grants SET revoked_at = now(), revoked_by = $2
			 WHERE user_id = $1 AND revoked_at IS NULL`,
			id, strings.TrimSpace(by))
		if err != nil {
			return fmt.Errorf("журнал отзыва: %w", err)
		}
		_, err = tx.Exec(ctx, `UPDATE users SET verified = false WHERE id = $1`, id)
		if err != nil {
			return fmt.Errorf("отзыв галочки: %w", err)
		}
	}

	return tx.Commit(ctx)
}

func printList(ctx context.Context, pool *pgxpool.Pool) error {
	rows, err := pool.Query(ctx,
		`SELECT coalesce(u.username, ''), u.display_name,
		        coalesce(u.verified_at::text, ''), coalesce(g.granted_by, ''), coalesce(g.note, '')
		   FROM users u
		   LEFT JOIN verification_grants g
		          ON g.user_id = u.id AND g.revoked_at IS NULL
		  WHERE u.verified
		  ORDER BY u.username`)
	if err != nil {
		return err
	}
	defer rows.Close()

	fmt.Printf("%-24s %-28s %-20s %s\n", "username", "имя", "выдано", "кем / причина")
	for rows.Next() {
		var username, displayName, at, by, note string
		if err := rows.Scan(&username, &displayName, &at, &by, &note); err != nil {
			return err
		}
		if len(at) > 19 {
			at = at[:19]
		}
		reason := strings.TrimSpace(by)
		if note != "" {
			reason += " · " + note
		}
		fmt.Printf("%-24s %-28s %-20s %s\n", "@"+username, displayName, at, reason)
	}
	return rows.Err()
}

func fail(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "nexus-verify: "+format+"\n", args...)
	os.Exit(1)
}
