// The sample daemon of Indium's Linux environment (plan section 13): a segmented HTTP downloader
// that runs in its own container. The app connects to the vsock port $INDIUM_PORT; both call each other's functions (those of
// Wasm/wit/indium.wit) with one JSON object per line.
//
// mfetch://host/path downloads http://host/path; mfetchs:// is https.
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime"
	"net"
	"net/http"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

type object = map[string]any

var (
	outMu sync.Mutex
	out   *json.Encoder

	mu    sync.Mutex
	jobs  = map[string]*job{}
	known []any

	// Answers the app still owes, by the number of the question.
	waiting sync.Map
	asked   atomic.Int64
	// The plug-in's own texts in the user's language, and that language.
	language atomic.Value
	texts    atomic.Value
)

type job struct {
	id          string
	name        string
	cancel      context.CancelFunc
	received    atomic.Int64
	total       int64
	connections int
	state       string
	client      *http.Client
}

func send(v any) {
	outMu.Lock()
	defer outMu.Unlock()
	if out != nil {
		_ = out.Encode(v)
	}
}

// tell calls a function of the app's and does not wait: without an id there is no reply.
func tell(method string, params object) {
	send(object{"type": "call", "method": method, "params": params})
}

// ask calls a function of the app's and waits for what it gives back.
func ask(method string, params object) (any, error) {
	id, answer := asked.Add(1), make(chan object, 1)
	waiting.Store(id, answer)
	send(object{"type": "call", "id": id, "method": method, "params": params})
	reply := <-answer
	if e, ok := reply["error"].(object); ok {
		return nil, errors.New(str(e["message"]))
	}
	return reply["result"], nil
}

func main() {
	port, _ := strconv.ParseUint(os.Getenv("INDIUM_PORT"), 10, 32)
	accept, err := listenVsock(uint32(port))
	if err != nil {
		fmt.Fprintln(os.Stderr, "listen:", err)
		os.Exit(1)
	}
	fmt.Println("linux-fetch listening on port", port, runtime.Version())
	for {
		conn, err := accept()
		if err != nil {
			fmt.Fprintln(os.Stderr, "accept:", err)
			os.Exit(1)
		}
		serve(conn)
	}
}

// t is a text in the user's language: those of locales/<language>.json, by the English in the code.
func t(english string) string {
	if known, ok := texts.Load().(object); ok && str(known[english]) != "" {
		return str(known[english])
	}
	return english
}

// One connection from the app at a time; it begins with its hello.
func serve(conn *os.File) {
	defer conn.Close()
	lines := bufio.NewScanner(conn)
	lines.Buffer(make([]byte, 64*1024), 32<<20)
	if !lines.Scan() {
		return
	}
	var hello object
	if json.Unmarshal(lines.Bytes(), &hello) != nil || hello["type"] != "hello" {
		return
	}
	outMu.Lock()
	out = json.NewEncoder(conn)
	outMu.Unlock()
	go func() {
		if found, err := ask("context.texts", object{}); err == nil {
			texts.Store(found)
		}
		if found, err := ask("context.language", object{}); err == nil && found != nil {
			language.Store(found)
		}
	}()
	for lines.Scan() {
		var message object
		if json.Unmarshal(lines.Bytes(), &message) == nil {
			handle(message)
		}
	}
	outMu.Lock()
	out = nil
	outMu.Unlock()
	mu.Lock()
	for _, j := range jobs {
		j.cancel()
	}
	mu.Unlock()
}

func handle(m object) {
	if m["type"] == "reply" {
		if number, ok := m["id"].(float64); ok {
			if answer, ok := waiting.LoadAndDelete(int64(number)); ok {
				answer.(chan object) <- m
			}
		}
		return
	}
	params, _ := m["params"].(object)
	switch m["method"] {
	case "daemon.tasks":
		list, _ := params["tasks"].([]any)
		mu.Lock()
		known = list
		mu.Unlock()
	case "engine.start":
		begin, _ := params["begin"].(object)
		start(begin)
	case "engine.stop":
		mu.Lock()
		if j := jobs[str(params["task"])]; j != nil {
			j.cancel()
			j.state = "stopped"
		}
		mu.Unlock()
	case "engine.add":
		offer, _ := params["offer"].(object)
		go answer(m["id"], func() (any, error) { return add(str(offer["url"])) })
	case "daemon.request":
		asked, _ := params["request"].(object)
		go answer(m["id"], func() (any, error) { return request(asked), nil })
	}
}

func answer(id any, work func() (any, error)) {
	result, err := work()
	if err != nil {
		// A MessageError is for the user to read as it is.
		send(object{"type": "reply", "id": id, "error": object{"name": "MessageError", "message": err.Error()}})
		return
	}
	send(object{"type": "reply", "id": id, "result": result})
}

func str(v any) string {
	s, _ := v.(string)
	return s
}

// newClient connects for one task: `mark` is the number the app gave with its `start`. The app holds the sockets
// that carry it (SO_MARK) to the task's own firewall, besides the plug-in's. Every daemon has to do this: from
// outside, one program's connections all look alike. The name server is asked with it too, so that the app knows
// for which task an address was looked up. 0: for no task.
func newClient(mark int) *http.Client {
	control := func(_, _ string, c syscall.RawConn) error {
		if mark == 0 {
			return nil
		}
		var failed error
		if err := c.Control(func(fd uintptr) {
			failed = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_MARK, mark)
		}); err != nil {
			return err
		}
		return failed
	}
	lookup := &net.Dialer{Timeout: 10 * time.Second, Control: control}
	dialer := &net.Dialer{Timeout: 20 * time.Second, Control: control,
		Resolver: &net.Resolver{PreferGo: true, Dial: lookup.DialContext}}
	return &http.Client{Transport: &http.Transport{
		DialContext:           dialer.DialContext,
		ResponseHeaderTimeout: 30 * time.Second,
		MaxIdleConnsPerHost:   16,
	}}
}

func target(input string) (string, error) {
	u, err := url.Parse(input)
	if err != nil {
		return "", err
	}
	switch u.Scheme {
	case "mfetch":
		u.Scheme = "http"
	case "mfetchs":
		u.Scheme = "https"
	case "http", "https":
	default:
		return "", errors.New("not an mfetch link")
	}
	return u.String(), nil
}

type head struct {
	size   int64
	ranges bool
	name   string
}

func probe(ctx context.Context, client *http.Client, link string) (head, error) {
	req, _ := http.NewRequestWithContext(ctx, "GET", link, nil)
	req.Header.Set("Range", "bytes=0-0")
	res, err := client.Do(req)
	if err != nil {
		return head{}, err
	}
	defer res.Body.Close()
	h := head{size: -1}
	switch res.StatusCode {
	case http.StatusPartialContent:
		h.ranges = true
		if cr := res.Header.Get("Content-Range"); strings.Contains(cr, "/") {
			h.size, _ = strconv.ParseInt(cr[strings.LastIndex(cr, "/")+1:], 10, 64)
		}
	case http.StatusOK:
		h.size = res.ContentLength
	default:
		return head{}, fmt.Errorf("HTTP %d", res.StatusCode)
	}
	if _, params, err := mime.ParseMediaType(res.Header.Get("Content-Disposition")); err == nil && params["filename"] != "" {
		h.name = filepath.Base(params["filename"])
	}
	if h.name == "" {
		h.name = path.Base(res.Request.URL.Path)
	}
	if h.name == "" || h.name == "/" || h.name == "." {
		h.name = "download"
	}
	return h, nil
}

func add(input string) (any, error) {
	link, err := target(input)
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	h, err := probe(ctx, newClient(0), link)
	if err != nil {
		return nil, fmt.Errorf(t("Couldn't connect to %s: %v"), link, err)
	}
	file := object{"name": h.name, "request": object{"url": link}}
	if h.size >= 0 {
		file["size"] = h.size
	}
	return object{"files": object{"files": []any{file}}}, nil
}

func start(p object) {
	id := str(p["task"])
	folder := str(p["folder"])
	descriptor, _ := p["descriptor"].(object)
	files, _ := p["files"].([]any)
	requests, _ := descriptor["requests"].([]any)
	if id == "" || len(files) == 0 || len(requests) == 0 {
		tell("report.state", object{"task": id, "state": object{"failed": t("There is no file to download")}})
		return
	}
	first, _ := files[0].(object)
	request, _ := requests[0].(object)
	rel := str(first["name"])
	if dir := str(first["path"]); dir != "" {
		rel = dir + "/" + rel
	}
	connections := 4
	if settings, ok := descriptor["settings"].(object); ok {
		if n, ok := settings["connections"].(float64); ok && n >= 1 && n <= 16 {
			connections = int(n)
		}
	}
	mark, _ := p["mark"].(float64)
	ctx, cancel := context.WithCancel(context.Background())
	j := &job{id: id, name: rel, cancel: cancel, connections: connections, state: "running", client: newClient(int(mark))}
	mu.Lock()
	if old := jobs[id]; old != nil {
		old.cancel()
	}
	jobs[id] = j
	mu.Unlock()
	go func() {
		err := run(ctx, j, str(request["url"]), filepath.Join(folder, rel))
		mu.Lock()
		defer mu.Unlock()
		switch {
		case ctx.Err() != nil:
			// Stopped by the app.
		case err != nil:
			j.state = "failed"
			tell("report.state", object{"task": id, "state": object{"failed": err.Error()}})
		default:
			j.state = "completed"
			tell("report.files", object{"task": id, "files": []any{object{"path": rel, "size": j.total, "received": j.total}}})
			tell("report.state", object{"task": id, "state": "completed"})
		}
	}()
}

func run(ctx context.Context, j *job, link, file string) error {
	h, err := probe(ctx, j.client, link)
	if err != nil {
		return err
	}
	j.total = h.size
	if err := os.MkdirAll(filepath.Dir(file), 0o755); err != nil {
		return err
	}
	if st, err := os.Stat(file); err == nil && h.size >= 0 && st.Size() == h.size {
		j.received.Store(h.size)
		return nil
	}
	f, err := os.OpenFile(file+".part", os.O_RDWR|os.O_CREATE, 0o644)
	if err != nil {
		return err
	}
	defer f.Close()
	n := j.connections
	if !h.ranges || h.size < int64(n)*256*1024 {
		n = 1
	}
	j.connections = n
	if h.size >= 0 {
		_ = f.Truncate(h.size)
	}
	done := make(chan struct{})
	go progress(j, done)
	defer close(done)

	var wg sync.WaitGroup
	errs := make(chan error, n)
	part := int64(0)
	if h.size > 0 {
		part = (h.size + int64(n) - 1) / int64(n)
	}
	for i := 0; i < n; i++ {
		from, to := int64(i)*part, int64(i+1)*part-1
		if to >= h.size {
			to = h.size - 1
		}
		wg.Add(1)
		go func() {
			defer wg.Done()
			if err := segment(ctx, j, link, f, from, to, n > 1); err != nil {
				errs <- err
			}
		}()
	}
	wg.Wait()
	close(errs)
	if err := <-errs; err != nil {
		return err
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	if h.size < 0 {
		j.total = j.received.Load()
	}
	f.Close()
	return os.Rename(file+".part", file)
}

// One range, tried again from where it stopped (three times).
func segment(ctx context.Context, j *job, link string, f *os.File, from, to int64, ranged bool) error {
	offset := from
	var last error
	for attempt := 0; attempt < 3; attempt++ {
		req, _ := http.NewRequestWithContext(ctx, "GET", link, nil)
		if ranged {
			req.Header.Set("Range", fmt.Sprintf("bytes=%d-%d", offset, to))
		}
		res, err := j.client.Do(req)
		if err != nil {
			last = err
			if ctx.Err() != nil {
				return ctx.Err()
			}
			continue
		}
		if ranged && res.StatusCode != http.StatusPartialContent || !ranged && res.StatusCode != http.StatusOK {
			res.Body.Close()
			return fmt.Errorf("HTTP %d", res.StatusCode)
		}
		buf := make([]byte, 128*1024)
		for {
			k, err := res.Body.Read(buf)
			if k > 0 {
				if _, werr := f.WriteAt(buf[:k], offset); werr != nil {
					res.Body.Close()
					return werr
				}
				offset += int64(k)
				j.received.Add(int64(k))
			}
			if err == io.EOF {
				res.Body.Close()
				if ranged && offset <= to {
					last = io.ErrUnexpectedEOF
					break
				}
				return nil
			}
			if err != nil {
				res.Body.Close()
				last = err
				break
			}
		}
		if ctx.Err() != nil {
			return ctx.Err()
		}
	}
	return last
}

func progress(j *job, done <-chan struct{}) {
	tick := time.NewTicker(500 * time.Millisecond)
	defer tick.Stop()
	last, lastAt := j.received.Load(), time.Now()
	for {
		select {
		case <-done:
			return
		case now := <-tick.C:
			got := j.received.Load()
			rate := float64(got-last) / now.Sub(lastAt).Seconds()
			last, lastAt = got, now
			amounts := object{"received": got, "rate": int64(rate), "info": object{"connections": strconv.Itoa(j.connections)}}
			if j.total >= 0 {
				amounts["expected"] = j.total
			}
			tell("report.progress", object{"task": j.id, "progress": amounts})
		}
	}
}

// MARK: Pages (ui.serve: runtime - every path of the plugin's page comes here)

func request(p object) any {
	reqPath := str(p["path"])
	query, _ := url.ParseQuery(str(p["query"]))
	switch {
	case reqPath == "/api/texts":
		return reply(200, "application/json", object{"language": language.Load(), "texts": texts.Load()})
	case reqPath == "/api/status":
		return reply(200, "application/json", status())
	case reqPath == "/api/probe":
		return reply(200, "application/json", probeNetwork(query.Get("proto"), query.Get("host"), query.Get("port")))
	case reqPath == "/" || reqPath == "/index.html":
		return object{"status": 200, "headers": object{"content-type": "text/html; charset=utf-8"}, "body": []byte(page)}
	}
	return reply(404, "application/json", object{"error": "not found"})
}

func reply(status int, kind string, value any) any {
	body, _ := json.Marshal(value)
	return object{"status": status, "headers": object{"content-type": kind + "; charset=utf-8"}, "body": body}
}

func status() any {
	var uts syscall.Utsname
	_ = syscall.Uname(&uts)
	release := make([]byte, 0, len(uts.Release))
	for _, c := range uts.Release {
		if c == 0 {
			break
		}
		release = append(release, byte(c))
	}
	alpine, _ := os.ReadFile("/etc/alpine-release")
	mu.Lock()
	defer mu.Unlock()
	list := []any{}
	for _, j := range jobs {
		list = append(list, object{"task": j.id, "name": j.name, "state": j.state, "received": j.received.Load(),
			"total": j.total, "connections": j.connections})
	}
	return object{"go": runtime.Version(), "kernel": string(release), "alpine": strings.TrimSpace(string(alpine)),
		"known": len(known), "jobs": list}
}

// Tries the network from inside the container: what the firewall lets through.
func probeNetwork(proto, host, port string) any {
	if proto == "" {
		proto = "tcp"
	}
	address := net.JoinHostPort(host, port)
	conn, err := net.DialTimeout(proto, address, 5*time.Second)
	if err == nil && proto == "udp" {
		_, err = conn.Write([]byte("probe"))
	}
	if conn != nil {
		conn.Close()
	}
	if err != nil {
		return object{"ok": false, "address": address, "proto": proto, "error": err.Error()}
	}
	return object{"ok": true, "address": address, "proto": proto}
}

const page = `<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Multi-Connection Download</title>
<style>body{font:16px -apple-system,sans-serif;margin:16px;color:#222}h1{font-size:20px}
.card{border:1px solid #ddd;border-radius:10px;padding:10px 12px;margin:8px 0}
.bar{height:6px;background:#eee;border-radius:3px;overflow:hidden}.bar>i{display:block;height:100%;background:#0a84ff}
small{color:#666}button{font-size:15px;margin:4px 4px 0 0}pre{white-space:pre-wrap;word-break:break-all}</style></head><body>
<h1>Multi-Connection Download (Linux Sample)</h1><div id="env"><small>Loading...</small></div><div id="jobs"></div>
<h2 style="font-size:17px">Firewall Test</h2>
<button onclick="probe('udp','224.0.0.251','5353')">mDNS 5353</button>
<button onclick="probe('tcp','1.1.1.1','80')">TCP 1.1.1.1:80</button>
<pre id="probe"></pre>
<script>
let texts={};const t=(s,...v)=>(texts[s]||s).replace(/\{(\d)\}/g,(_,i)=>v[i]);
async function translate(){const g=await (await fetch('/api/texts')).json();texts=g.texts||{};document.documentElement.lang=g.language||'en';
document.title=t(document.title);for(const e of document.querySelectorAll('h1,h2,#env small'))e.textContent=t(e.textContent);}
const fmt=(n)=>n<0?'?':n>1048576?(n/1048576).toFixed(1)+' MB':(n/1024).toFixed(0)+' KB';
async function load(){const s=await (await fetch('/api/status')).json();
document.getElementById('env').innerHTML='<small>Alpine '+s.alpine+' &middot; '+t('kernel {0}',s.kernel)+' &middot; '+s.go+' &middot; '+t('tasks at start: {0}',s.known)+'</small>';
document.getElementById('jobs').innerHTML=s.jobs.map(j=>'<div class="card"><b>'+j.name+'</b> <small>'+j.state+' &middot; '+t('connections: {0}',j.connections)+'</small><div class="bar"><i style="width:'+(j.total>0?100*j.received/j.total:0)+'%"></i></div><small>'+fmt(j.received)+' / '+fmt(j.total)+'</small></div>').join('')||'<small>'+t('No tasks')+'</small>';}
async function probe(p,h,port){const r=await (await fetch('/api/probe?proto='+p+'&host='+h+'&port='+port)).json();
document.getElementById('probe').textContent=JSON.stringify(r,null,1);}
translate().finally(load);setInterval(load,1000);
</script></body></html>`
