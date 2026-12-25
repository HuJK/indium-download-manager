// The probe as a daemon in the Linux environment: see ../README.md.
package main

import (
	"bufio"
	"bytes"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
)

type object = map[string]any
type list = []any

// refused is `{ name, message }`.
type refused struct{ name, message string }

func (r *refused) Error() string { return r.name + ": " + r.message }

var (
	lock    sync.Mutex
	out     *json.Encoder
	number  int
	replies = map[int]chan object{}
	// What a scenario waits for, by task and kind of event.
	waiting = map[string]chan object{}
	known   list
	states  = list{}
	heard   = list{}
)

func send(line object) {
	lock.Lock()
	defer lock.Unlock()
	_ = out.Encode(line)
}

func tell(method string, params object) {
	send(object{"type": "call", "method": method, "params": params})
}

func ask(method string, params object) (any, error) {
	lock.Lock()
	number++
	id, reply := number, make(chan object, 1)
	replies[id] = reply
	lock.Unlock()
	send(object{"type": "call", "id": id, "method": method, "params": params})
	answer := <-reply
	if e, ok := answer["error"].(object); ok {
		return nil, &refused{str(e["name"]), str(e["message"])}
	}
	return answer["result"], nil
}

func must(value any, err error) any {
	if err != nil {
		panic(err)
	}
	return value
}

func check(err error) {
	if err != nil {
		panic(err)
	}
}

func nameOf(_ any, err error) any {
	if r, ok := err.(*refused); ok {
		return r.name
	}
	return nil
}

func next(task, kind string) chan object {
	lock.Lock()
	defer lock.Unlock()
	event := make(chan object, 1)
	waiting[task+kind] = event
	return event
}

func came(task, kind string, value object) {
	lock.Lock()
	defer lock.Unlock()
	if event := waiting[task+kind]; event != nil {
		event <- value
		delete(waiting, task+kind)
	}
}

func str(v any) string           { s, _ := v.(string); return s }
func obj(v any) object           { o, _ := v.(object); return o }
func items(v any) list           { l, _ := v.(list); return l }
func setting(name string) string { return str(obj(must(ask("context.settings", object{})))[name]) }
func host(address any) string    { u, _ := url.Parse(str(address)); return u.Host }

func main() {
	port, err := strconv.Atoi(os.Getenv("INDIUM_PORT"))
	check(err)
	accept, err := listenVsock(uint32(port))
	check(err)
	for {
		conn, err := accept()
		check(err)
		serve(conn)
	}
}

func serve(conn *os.File) {
	defer conn.Close()
	lines := bufio.NewScanner(conn)
	lines.Buffer(make([]byte, 64*1024), 8<<20)
	var hello object
	if !lines.Scan() || json.Unmarshal(lines.Bytes(), &hello) != nil || hello["type"] != "hello" {
		return
	}
	out = json.NewEncoder(conn)
	for lines.Scan() {
		var m object
		if json.Unmarshal(lines.Bytes(), &m) != nil {
			continue
		}
		if m["type"] == "reply" {
			id, _ := m["id"].(float64)
			lock.Lock()
			reply := replies[int(id)]
			delete(replies, int(id))
			lock.Unlock()
			if reply != nil {
				reply <- m
			}
			continue
		}
		called(m["id"], str(m["method"]), obj(m["params"]))
	}
}

// Events are heard in their order; what takes a while goes on beside them.
func called(id any, method string, p object) {
	answer := func(work func() any) {
		defer func() {
			if e := recover(); e != nil {
				r, ok := e.(*refused)
				if !ok {
					r = &refused{"Error", fmt.Sprint(e)}
				}
				send(object{"type": "reply", "id": id, "error": object{"name": r.name, "message": r.message}})
			}
		}()
		send(object{"type": "reply", "id": id, "result": work()})
	}
	task := str(p["task"])
	switch method {
	case "engine.add":
		go answer(func() any { return add(obj(p["offer"])) })
	case "engine.start":
		begin := obj(p["begin"])
		go answer(func() any {
			value := scenario(host(obj(items(obj(begin["descriptor"])["requests"])[0])["url"]), begin)
			if value != nil {
				tell("report.save", object{"task": begin["task"], "value": value})
				tell("report.state", object{"task": begin["task"], "state": "completed"})
			}
			return nil
		})
	case "engine.update":
		came(task, "update", obj(p["change"]))
	case "engine.child":
		came(task, str(p["news"]), obj(p["child"]))
	case "engine.page":
		if message := obj(obj(p["detail"])["message"]); message != nil {
			came(task, "message", message)
		}
	case "engine.priority":
		came(task, "priority", p)
	case "engine.stop":
		tell("storage.set", object{"key": "stopped", "value": p["reason"]})
	case "engine.settings":
		came("", "settings", p)
	case "daemon.tasks":
		known = list{}
		for _, t := range items(p["tasks"]) {
			known = append(known, object{"title": obj(t)["title"], "state": obj(t)["state"]})
		}
	case "daemon.task":
		states = append(states, obj(p["task"])["state"])
	case "daemon.browser":
		event, tab := obj(p["event"]), object{}
		isHeard := true
		if e := obj(event["download"]); e != nil {
			tab = obj(e["tab"])
			heard = append(heard, list{"download", e["ref"], obj(e["response"])["type"], obj(e["can"])["reissue"], tab["id"]})
		} else if e := obj(event["message"]); e != nil {
			tab = obj(e["tab"])
			heard = append(heard, list{"message", e["data"], e["url"], e["mainFrame"], tab["title"]})
		} else {
			isHeard = strings.HasPrefix(str(obj(event["openApp"])["url"]), "mail")
		}
		send(object{"type": "reply", "id": id, "result": isHeard})
	case "daemon.request":
		go answer(func() any { return request(obj(p["request"])) })
	}
}

func add(offer object) any {
	if file := obj(offer["file"]); file != nil {
		part, _ := base64.StdEncoding.DecodeString(str(must(ask("picked.read", object{"handle": file["handle"], "offset": 2, "length": 3}))))
		return object{"files": object{"files": list{object{"name": file["name"], "size": file["size"]}, object{"name": string(part)}}}}
	}
	switch host(offer["url"]) {
	case "no":
		return "no"
	case "list":
		return object{"files": object{"name": "Album", "files": list{
			object{"name": "a.bin", "size": 5, "request": object{"url": "https://a.test/a.bin", "headers": object{"X-Probe": "1"}}},
			object{"name": "b.bin", "path": "sub", "labels": object{"n": "1"}}}}}
	case "login":
		return object{"needsLogin": object{"account": "site", "message": "sign in"}}
	case "settings":
		return object{"needsSettings": nil}
	case "message":
		panic(&refused{"MessageError", "told you"})
	}
	return "asIs"
}

func scenario(name string, begin object) any {
	task := str(begin["task"])
	with := func(more object) object { more["task"] = task; return more }
	listening := func() { tell("report.progress", with(object{"progress": object{"received": 0, "phase": "listening"}})) }
	switch name {
	case "context":
		return object{"word": setting("word"), "languages": must(ask("context.languages", object{})), "language": must(ask("context.language", object{})),
			"texts": must(ask("context.texts", object{}))}
	case "begin":
		first := obj(items(obj(begin["descriptor"])["requests"])[0])
		return object{"files": begin["files"], "kind": begin["kind"], "name": begin["name"], "saved": begin["saved"], "children": begin["children"], "pages": begin["pages"],
			"choose": begin["choose"], "file": begin["file"], "url": first["url"], "headers": first["headers"], "options": obj(begin["descriptor"])["options"]}
	case "play":
		event := next(task, "priority")
		tell("report.setFileName", with(object{"name": "film.mkv"}))
		tell("report.files", with(object{"files": list{object{"path": "film.mkv", "size": 100, "received": 40, "ready": list{list{0, 40}}}}}))
		tell("report.progress", with(object{"progress": object{"received": 40, "expected": 100, "rate": 7, "phase": "half", "info": object{"peers": "3"}}}))
		return (<-event)["files"]
	case "folder":
		at := func(path string) string { return filepath.Join(str(begin["folder"]), path) }
		check(os.MkdirAll(at("sub"), 0o755))
		check(os.WriteFile(at("sub/a.txt"), []byte("hello"), 0o644))
		f, err := os.OpenFile(at("sub/a.txt"), os.O_APPEND|os.O_WRONLY, 0)
		check(err)
		_, err = f.WriteString(" there")
		check(err)
		check(f.Close())
		check(os.Rename(at("sub/a.txt"), at("b.txt")))
		text, err := os.ReadFile(at("b.txt"))
		check(err)
		_, gone := os.Stat(at("sub/a.txt"))
		_, outside := os.ReadFile(at("../outside"))
		return object{"text": string(text), "size": len(text), "old": gone == nil, "outside": outside != nil}
	case "names":
		folder := str(begin["folder"])
		can, own := must(ask("files.info", with(object{}))).(object), must(ask("files.info", object{})).(object)
		check(os.MkdirAll(filepath.Join(folder, ".config"), 0o755))
		check(os.WriteFile(filepath.Join(folder, ".config/a.txt"), []byte("dot"), 0o644))
		check(os.WriteFile(filepath.Join(folder, "b.txt"), []byte("one"), 0o644))
		tell("report.files", with(object{"files": list{object{"path": ".config/a.txt", "size": 3, "received": 3}, object{"path": "b.txt", "size": 3, "received": 3}}}))
		colon := os.WriteFile(filepath.Join(folder, "a:b"), nil, 0o644)
		return object{"colon": colon != nil, "own": own["mode"], "mode": can["mode"], "names": can["names"], "forbidden": can["forbidden"],
			"reserved": can["reserved"], "maxName": can["maxName"]}
	case "storage":
		get := func() any { return must(ask("storage.get", object{"key": "k"})) }
		before := get()
		must(ask("storage.set", object{"key": "k", "value": "v"}))
		now, keys := get(), list{}
		for _, k := range items(must(ask("storage.keys", object{}))) {
			if k == "k" {
				keys = append(keys, k)
			}
		}
		must(ask("storage.remove", object{"key": "k"}))
		return object{"before": before, "now": now, "keys": keys, "after": get()}
	case "crypto":
		sequence := func(n, from int) []byte {
			b := make([]byte, n)
			for i := range b {
				b[i] = byte(i + from)
			}
			return b
		}
		text := base64.StdEncoding.EncodeToString
		run := func(method string, params object, data []byte) ([]byte, error) {
			params["data"] = text(data)
			answer, err := ask("crypto."+method, params)
			if err != nil {
				return nil, err
			}
			return base64.StdEncoding.DecodeString(str(answer))
		}
		sum := func(hash string, data []byte) string {
			made, err := run("digest", object{"hash": hash}, data)
			check(err)
			return hex.EncodeToString(made)
		}
		data := sequence(100, 0)
		mac, err := run("hmac", object{"hash": "SHA-512", "key": text(sequence(20, 7))}, data)
		check(err)
		answer := object{"digest": sum("SHA-256", data), "empty": sum("SHA-1", nil), "hmac": hex.EncodeToString(mac)}
		for short, cipher := range map[string]object{
			"cbc": {"name": "AES-CBC", "iv": text(sequence(16, 1))},
			"ctr": {"name": "AES-CTR", "iv": text(bytes.Repeat([]byte{255}, 16)), "counterLength": 32},
			"gcm": {"name": "AES-GCM", "iv": text(sequence(12, 0)), "additionalData": text(sequence(3, 0))},
		} {
			cipher["key"] = text(sequence(32, 100))
			made, err := run("encrypt", object{"cipher": cipher}, data)
			check(err)
			back, err := run("decrypt", object{"cipher": cipher}, made)
			check(err)
			answer[short] = list{sum("SHA-1", made), bytes.Equal(back, data)}
			if short == "gcm" {
				made[0] ^= 1
				answer["altered"] = nameOf(run("decrypt", object{"cipher": cipher}, made))
			}
		}
		answer["unknown"] = nameOf(run("digest", object{"hash": "MD5"}, data))
		return answer
	case "subtask":
		done := next(task, "finished")
		child := obj(must(ask("subtasks.create", with(object{"order": object{"files": list{object{"name": "data.bin", "request": object{"url": setting("server") + "/data.bin"}}}}}))))
		last := <-done
		return object{"engine": child["engine"], "first": child["state"], "same": child["id"] == last["id"], "state": last["state"], "files": last["files"]}
	case "refused":
		return object{
			"scheme": nameOf(ask("subtasks.create", with(object{"order": object{"files": list{object{"request": object{"url": "file:///etc/passwd"}}}}}))),
			"page":   nameOf(ask("web.open", with(object{"options": object{"url": "https://elsewhere.test/"}}))),
			"host":   nameOf(ask("http.fetch", object{"request": object{"url": "https://elsewhere.test/"}}))}
	case "page":
		message := next(task, "message")
		pages := func() int { return len(items(must(ask("web.pages", with(object{}))))) }
		page := obj(must(ask("web.open", with(object{"options": object{"url": "https://a.test/page"}}))))
		value := must(ask("web.evaluate", object{"page": page["id"], "body": "return arg.x", "arg": object{"x": list{1, "two"}}}))
		event, there := <-message, pages()
		must(ask("web.close", object{"page": page["id"]}))
		return object{"url": page["url"], "title": page["title"], "value": value, "data": event["data"], "from": event["url"], "mainFrame": event["mainFrame"], "pages": there, "left": pages()}
	case "ask":
		fields := list{object{"name": "word", "title": "Word", "type": "string"}}
		form := must(ask("prompt.form", with(object{"fields": fields, "question": object{"title": "Password", "message": "Which?"}})))
		names, files := list{"a", "b", "c"}, list{}
		for _, i := range items(must(ask("prompt.files", with(object{"files": list{object{"name": "a"}, object{"name": "b", "path": "sub", "size": 3}, object{"name": "c"}}})))) {
			files = append(files, names[int(i.(float64))])
		}
		return object{"form": form, "files": files, "closed": must(ask("prompt.form", with(object{"fields": fields, "question": object{"title": "Again"}})))}
	case "fetch":
		response := obj(must(ask("http.fetch", object{"request": object{"url": setting("server") + "/echo?q=1", "method": "POST", "headers": object{"X-Probe": "yes"},
			"body": base64.StdEncoding.EncodeToString([]byte("body"))}})))
		var kind any
		for _, pair := range items(response["headers"]) {
			if strings.EqualFold(str(items(pair)[0]), "content-type") {
				kind = items(pair)[1]
			}
		}
		body, _ := base64.StdEncoding.DecodeString(str(response["body"]))
		return object{"status": response["status"], "type": kind, "body": string(body)}
	case "jar":
		here := func() any { return must(ask("jar.has", object{"host": "a.test", "name": "sid"})) }
		mine := object{"name": "mine"}
		before := here()
		must(ask("jar.save", mine))
		must(ask("jar.clear", object{}))
		cleared := here()
		must(ask("jar.load", mine))
		saved, cookies := must(ask("jar.list", object{})), list{}
		for _, c := range items(must(ask("jar.read", object{"url": "https://a.test/"}))) {
			cookies = append(cookies, list{obj(c)["name"], obj(c)["value"]})
		}
		must(ask("jar.remove", mine))
		return object{"before": before, "cleared": cleared, "loaded": here(), "list": saved, "cookies": cookies,
			"other": nameOf(ask("jar.read", object{"url": "https://elsewhere.test/"})), "left": must(ask("jar.list", object{}))}
	case "media":
		probed := must(ask("media.ffprobe", with(object{"args": list{"b.txt"}})))
		run := must(ask("media.start", with(object{"args": list{"-i", "b.txt", "out.mp4"}})))
		var last any
		for {
			progress := must(ask("media.next", object{"id": run}))
			if progress == nil {
				break
			}
			last = obj(progress)["seconds"]
		}
		return object{"probed": probed, "last": last, "failed": nameOf(ask("media.ffmpeg", with(object{"args": list{"fail"}})))}
	case "socket":
		conn, err := net.Dial("tcp", strings.TrimPrefix(setting("server"), "http://"))
		check(err)
		_, err = conn.Write([]byte("GET /data.bin HTTP/1.0\r\nHost: probe\r\n\r\n"))
		check(err)
		all, err := io.ReadAll(conn)
		check(err)
		head, body, _ := strings.Cut(string(all), "\r\n\r\n")
		_, no := net.Dial("tcp", "10.9.9.9:80")
		return object{"answer": strings.Split(head, " ")[1], "body": body, "refused": no != nil}
	case "settings":
		event := next("", "settings")
		listening()
		news := <-event
		return object{"word": obj(news["settings"])["word"], "changed": news["changed"], "now": setting("word")}
	case "update":
		event := next(task, "update")
		listening()
		return object{"options": (<-event)["options"]}
	case "fail":
		panic(&refused{"MessageError", "told you"})
	case "login":
		tell("report.state", with(object{"state": object{"needsLogin": object{"account": "site", "message": "again"}}}))
		return nil
	case "stop":
		listening()
		return nil
	}
	panic("no scenario " + name)
}

func request(r object) any {
	answer := func(status int, headers object, value any) any {
		body, _ := json.Marshal(value)
		return object{"status": status, "headers": headers, "body": body}
	}
	switch r["path"] {
	case "/api/known":
		return answer(200, object{}, object{"known": known})
	case "/api/echo":
		body, _ := base64.StdEncoding.DecodeString(str(r["body"]))
		return answer(201, object{"X-Probe": obj(r["headers"])["x-probe"]}, object{"method": r["method"], "query": r["query"], "body": string(body)})
	case "/api/bytes":
		return object{"status": 200, "headers": object{}, "body": []byte{0, 255, 16}}
	case "/api/create":
		at := func(name string) object {
			return object{"name": name, "request": object{"url": "https://a.test/" + name}}
		}
		made := obj(must(ask("tasks.create", object{"draft": object{"name": "Made", "files": list{at("a.bin"), at("b.bin")}, "options": object{"depth": 2}, "request": "r1"}})))
		if made == nil {
			return answer(200, object{}, object{"made": nil})
		}
		added := items(must(ask("tasks.add", object{"id": made["id"], "files": list{at("c.bin")}})))
		files, mine := list{}, list{}
		for _, f := range items(obj(must(ask("tasks.info", object{"id": made["id"]})))["files"]) {
			files = append(files, obj(f)["name"])
		}
		for _, t := range items(must(ask("tasks.mine", object{}))) {
			mine = append(mine, obj(t)["title"])
		}
		return answer(200, object{}, object{"managed": made["managed"], "added": len(added), "files": files, "mine": mine})
	case "/api/browser":
		tab := obj(items(must(ask("browser.tabs", object{})))[0])
		value := must(ask("browser.evaluate", object{"tab": tab["id"], "body": "return arg", "arg": object{"a": list{1}}}))
		must(ask("browser.setBadge", object{"button": "go", "text": "3"}))
		found := obj(items(must(ask("browser.requests", object{"tab": tab["id"]})))[0])
		opened := obj(must(ask("browser.open", object{"url": "https://a.test/new", "active": false})))
		return answer(200, object{}, object{"heard": heard, "title": tab["title"], "value": value, "opened": opened["url"],
			"found": list{found["ref"], obj(found["response"])["size"], obj(found["headers"])["Referer"]},
			"wrong": nameOf(ask("browser.present", object{})), "records": must(ask("browser.record", object{"kind": "mse"}))})
	case "/api/states":
		return answer(200, object{}, object{"states": states})
	}
	panic(&refused{"MessageError", "told you"})
}
