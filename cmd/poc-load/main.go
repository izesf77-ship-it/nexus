// Command poc-load measures end-to-end delivery through the POC server.
//
// It seeds one chat with N recipient devices, connects them over WebSocket,
// sends M messages concurrently and reports send + delivery latency and
// throughput. Results are printed as JSON for docs/stage2/POC_RESULTS.md.
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"net/http"
	"os"
	"sort"
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"
)

type seedEnv struct {
	UserID   string `json:"user_id"`
	DeviceID string `json:"device_id"`
	Token    string `json:"token"`
}

type seedResp struct {
	Alice  seedEnv `json:"alice"`
	Bob    seedEnv `json:"bob"`
	ChatID string  `json:"chat_id"`
}

type loadResult struct {
	mu       sync.Mutex
	seen     map[int64]map[string]time.Time // chat_seq -> device -> arrival
	sendAt   map[int64]time.Time            // chat_seq -> send completion
	acks     int
	recvErrs int
}

func newResult() *loadResult {
	return &loadResult{seen: make(map[int64]map[string]time.Time), sendAt: make(map[int64]time.Time)}
}

func (r *loadResult) addArrival(seq int64, device string, at time.Time) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.seen[seq] == nil {
		r.seen[seq] = make(map[string]time.Time)
	}
	if _, ok := r.seen[seq][device]; !ok {
		r.seen[seq][device] = at
	}
}

func (r *loadResult) addSend(seq int64, at time.Time) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.sendAt[seq] = at
}

func main() {
	var (
		server   = flag.String("server", "http://127.0.0.1:8090", "POC server base URL")
		messages = flag.Int("messages", 500, "number of messages")
		devices  = flag.Int("devices", 5, "recipient devices")
		workers  = flag.Int("workers", 16, "concurrent senders")
		timeout  = flag.Duration("timeout", 120*time.Second, "overall timeout")
	)
	flag.Parse()

	ctx, cancel := context.WithTimeout(context.Background(), *timeout)
	defer cancel()

	seed, err := seedChat(ctx, *server)
	if err != nil {
		fmt.Fprintln(os.Stderr, "seed:", err)
		os.Exit(1)
	}
	recips := []seedEnv{seed.Bob}
	for i := 1; i < *devices; i++ {
		d, err := createDevice(ctx, *server, seed.Bob.UserID, "android", fmt.Sprintf("Bob device %d", i+1))
		if err != nil {
			fmt.Fprintln(os.Stderr, "device:", err)
			os.Exit(1)
		}
		recips = append(recips, d)
	}

	res := newResult()
	var readers sync.WaitGroup
	for _, dev := range recips {
		readers.Add(1)
		go func(dev seedEnv) {
			defer readers.Done()
			readLoop(ctx, *server, dev, res)
		}(dev)
	}
	// Let the WebSocket handshakes complete before the first send.
	time.Sleep(700 * time.Millisecond)

	start := time.Now()
	jobs := make(chan int)
	var sendWg sync.WaitGroup
	var sendMu sync.Mutex
	sendErrs := 0
	var sendLat []float64
	for w := 0; w < *workers; w++ {
		sendWg.Add(1)
		go func() {
			defer sendWg.Done()
			for i := range jobs {
				t0 := time.Now()
				seq, err := sendMessage(ctx, *server, seed.Alice, seed.ChatID, fmt.Sprintf("load-%d", i))
				elapsedMS := float64(time.Since(t0).Microseconds()) / 1000.0
				if err != nil {
					sendMu.Lock()
					sendErrs++
					sendMu.Unlock()
					continue
				}
				sendMu.Lock()
				sendLat = append(sendLat, elapsedMS)
				sendMu.Unlock()
				res.addSend(seq, t0)
			}
		}()
	}
	for i := 0; i < *messages; i++ {
		jobs <- i
	}
	close(jobs)
	sendWg.Wait()
	sendElapsed := time.Since(start)

	deadline := time.Now().Add(*timeout)
	for time.Now().Before(deadline) {
		res.mu.Lock()
		complete := 0
		for seq := range res.sendAt {
			if len(res.seen[seq]) == len(recips) {
				complete++
			}
		}
		total := len(res.sendAt)
		res.mu.Unlock()
		if complete == total && total == *messages-sendErrs {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	elapsed := time.Since(start)

	var deliver []float64
	missing := 0
	res.mu.Lock()
	for seq, t0 := range res.sendAt {
		byDevice, ok := res.seen[seq]
		if !ok || len(byDevice) < len(recips) {
			missing++
			continue
		}
		var last time.Time
		for _, t := range byDevice {
			if t.After(last) {
				last = t
			}
		}
		deliver = append(deliver, float64(last.Sub(t0).Microseconds())/1000.0)
	}
	acks := res.acks
	res.mu.Unlock()
	cancel()
	readers.Wait()

	report := map[string]any{
		"messages":             *messages,
		"devices":              len(recips),
		"workers":              *workers,
		"send_errors":          sendErrs,
		"missing_deliveries":   missing,
		"acks":                 acks,
		"send_elapsed_ms":      sendElapsed.Milliseconds(),
		"elapsed_ms":           elapsed.Milliseconds(),
		"throughput_msg_per_s": float64(*messages-sendErrs) / elapsed.Seconds(),
		"send_ms":              percentiles(sendLat),
		"delivery_ms":          percentiles(deliver),
	}
	out, _ := json.MarshalIndent(report, "", "  ")
	fmt.Println(string(out))
}

func percentiles(v []float64) map[string]float64 {
	if len(v) == 0 {
		return map[string]float64{}
	}
	sort.Float64s(v)
	p := func(q float64) float64 {
		idx := int(q * float64(len(v)-1))
		return v[idx]
	}
	sum := 0.0
	for _, x := range v {
		sum += x
	}
	return map[string]float64{
		"p50": p(0.50), "p95": p(0.95), "p99": p(0.99),
		"max": v[len(v)-1], "avg": sum / float64(len(v)),
	}
}

func readLoop(ctx context.Context, server string, dev seedEnv, res *loadResult) {
	wsURL := "ws" + server[len("http"):] + "/poc/v1/ws?token=" + dev.Token + "&since_seq=0"
	conn, _, err := websocket.Dial(ctx, wsURL, &websocket.DialOptions{
		HTTPHeader: http.Header{"X-Device-Id": []string{dev.DeviceID}},
	})
	if err != nil {
		res.mu.Lock()
		res.recvErrs++
		res.mu.Unlock()
		return
	}
	defer conn.CloseNow()

	for {
		_, data, err := conn.Read(ctx)
		if err != nil {
			return
		}
		var frame struct {
			Type  string `json:"type"`
			Event *struct {
				Seq int64 `json:"seq"`
			} `json:"event"`
		}
		if err := json.Unmarshal(data, &frame); err != nil || frame.Type != "event" || frame.Event == nil {
			continue
		}
		res.addArrival(frame.Event.Seq, dev.DeviceID, time.Now())
		ack, _ := json.Marshal(map[string]any{"type": "ack", "seq": frame.Event.Seq})
		writeCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
		err = conn.Write(writeCtx, websocket.MessageText, ack)
		cancel()
		if err == nil {
			res.mu.Lock()
			res.acks++
			res.mu.Unlock()
		}
	}
}

func seedChat(ctx context.Context, server string) (seedResp, error) {
	var out seedResp
	req, _ := http.NewRequestWithContext(ctx, http.MethodPost, server+"/poc/v1/dev/seed", bytes.NewReader([]byte(`{}`)))
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return out, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusCreated {
		return out, fmt.Errorf("seed status %d", resp.StatusCode)
	}
	return out, json.NewDecoder(resp.Body).Decode(&out)
}

func createDevice(ctx context.Context, server, userID, platform, name string) (seedEnv, error) {
	body, _ := json.Marshal(map[string]string{"user_id": userID, "platform": platform, "name": name})
	req, _ := http.NewRequestWithContext(ctx, http.MethodPost, server+"/poc/v1/dev/devices", bytes.NewReader(body))
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return seedEnv{}, err
	}
	defer resp.Body.Close()
	var out seedEnv
	return out, json.NewDecoder(resp.Body).Decode(&out)
}

func sendMessage(ctx context.Context, server string, dev seedEnv, chatID, text string) (int64, error) {
	body, _ := json.Marshal(map[string]any{
		"client_msg_id": uuid.NewString(),
		"type":          "text",
		"payload":       map[string]string{"text": text},
	})
	req, _ := http.NewRequestWithContext(ctx, http.MethodPost,
		server+"/poc/v1/chats/"+chatID+"/messages", bytes.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+dev.Token)
	req.Header.Set("X-Device-Id", dev.DeviceID)
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusCreated && resp.StatusCode != http.StatusOK {
		return 0, fmt.Errorf("status %d", resp.StatusCode)
	}
	var out struct {
		ChatSeq int64 `json:"chat_seq"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		return 0, err
	}
	return out.ChatSeq, nil
}
