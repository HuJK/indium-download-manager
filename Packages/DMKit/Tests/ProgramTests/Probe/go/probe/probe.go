// Package probe is the probe as a component written in Go: see ../../README.md.
//
// A call of the app's ends when every goroutine waits and none of them for the app. So a scenario does not wait for an event
// of another call: it says what is to be done then (`when`), and that call does it.
package probe

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"time"

	"go.bytecodealliance.org/pkg/wit/async"
	. "go.bytecodealliance.org/pkg/wit/types"
	"wit_component/indium_plugin_context"
	"wit_component/indium_plugin_crypto"
	"wit_component/indium_plugin_engine"
	"wit_component/indium_plugin_folder"
	"wit_component/indium_plugin_http"
	"wit_component/indium_plugin_jar"
	"wit_component/indium_plugin_media"
	"wit_component/indium_plugin_page"
	"wit_component/indium_plugin_prompt"
	"wit_component/indium_plugin_report"
	"wit_component/indium_plugin_files"
	"wit_component/indium_plugin_storage"
	"wit_component/indium_plugin_subtasks"
	. "wit_component/indium_plugin_types"
	"wit_component/indium_plugin_web"
	"wit_component/wasi_clocks_monotonic_clock"
	"wit_component/wasi_sockets_types"
)

type Object = map[string]any
type List = []any

// Refused is what a function threw; `Catch` makes the answer of it.
type Refused struct{ Error }

func Get[T any](result Result[T, Error]) T {
	if result.IsErr() {
		panic(Refused{result.Err()})
	}
	return result.Ok()
}

func Refuse(name, message string) { panic(Refused{Error{Name: name, Message: message}}) }

func check(err error) {
	if err != nil {
		Refuse("Error", err.Error())
	}
}

func Catch[T any](out *Result[T, Error]) {
	if caught := recover(); caught != nil {
		refused, ok := caught.(Refused)
		if !ok {
			panic(caught)
		}
		*out = Err[T](refused.Error)
	}
}

func Value(any Any) (value any) {
	check(json.Unmarshal([]byte(any.Json), &value))
	return
}

func AnyOf(value any) Any {
	text, err := json.Marshal(value)
	check(err)
	return Any{Json: string(text)}
}

func Values(list []Tuple2[string, Any]) Object {
	out := Object{}
	for _, pair := range list {
		out[pair.F0] = Value(pair.F1)
	}
	return out
}

func Texts(list []Tuple2[string, string]) Object {
	out := Object{}
	for _, pair := range list {
		out[pair.F0] = pair.F1
	}
	return out
}

// Or is the value, or null.
func Or[T any](option Option[T]) any {
	if option.IsNone() {
		return nil
	}
	return option.Some()
}

func nameOf[T any](result Result[T, Error]) any {
	if result.IsErr() {
		return result.Err().Name
	}
	return nil
}

func setting(name string) string {
	text, _ := Values(indium_plugin_context.Settings())[name].(string)
	return text
}

func State(state TaskState) string {
	switch state {
	case TaskState_Queued:
		return "queued"
	case TaskState_Downloading:
		return "downloading"
	case TaskState_Completed:
		return "completed"
	case TaskState_Paused:
		return "paused"
	}
	return "other"
}

func File(name, url string) FileSpec {
	spec := FileSpec{Name: Some(name)}
	if url != "" {
		spec.Request = Some(Request{Url: url})
	}
	return spec
}

func told(task, phase string) {
	indium_plugin_report.Progress(task, indium_plugin_report.Amounts{Phase: Some(phase)})
}

func done(task string, value any) {
	indium_plugin_report.Save(task, AnyOf(value))
	indium_plugin_report.State(task, indium_plugin_report.MakeTaskStatusCompleted())
}

// What scenarios go on with, by task and kind of event: whichever comes last, the scenario or the event, does it.
type meeting struct {
	events []any
	then   func(any)
}

var meetings = map[string]*meeting{}

func expect(task, kind string) { meetings[task+kind] = &meeting{} }

func when(task, kind string, then func(any)) {
	m := meetings[task+kind]
	if len(m.events) > 0 {
		delete(meetings, task+kind)
		then(m.events[0])
	} else {
		m.then = then
	}
}

func Came(task, kind string, value any) {
	m := meetings[task+kind]
	if m == nil {
		return
	}
	if m.then == nil {
		m.events = append(m.events, value)
		return
	}
	delete(meetings, task+kind)
	m.then(value)
}

func Host(url string) string {
	_, rest, _ := strings.Cut(url, "://")
	host, _, _ := strings.Cut(rest, "/")
	return host
}

// Scenario does what the task's address names. What came of it, or nil: it goes on, or is over.
func Scenario(begin indium_plugin_engine.Begin) any {
	task := begin.Task
	switch name := Host(begin.Descriptor.Requests[0].Url); name {
	case "context":
		return Object{"api": indium_plugin_context.ApiVersion(), "word": setting("word"), "languages": indium_plugin_context.Languages(), "language": Or(indium_plugin_context.Language()),
			"texts": Texts(indium_plugin_context.Texts())}
	case "begin":
		files := List{}
		for _, f := range begin.Files {
			files = append(files, Object{"name": f.Name, "path": f.Path, "size": Or(f.Size)})
		}
		var saved, file any
		if begin.Saved.IsSome() {
			saved = Value(begin.Saved.Some())
		}
		if begin.File.IsSome() {
			file = begin.File.Some().Name
		}
		first := begin.Descriptor.Requests[0]
		return Object{"files": files, "kind": []string{"file", "folder", "unknown"}[begin.Kind], "name": Or(begin.Name), "saved": saved,
			"children": make(List, len(begin.Children)), "pages": make(List, len(begin.Pages)), "choose": begin.Choose, "file": file,
			"url": first.Url, "headers": Texts(first.Headers), "options": Values(begin.Descriptor.Options)}
	case "play":
		expect(task, "priority")
		indium_plugin_report.SetFileName(task, "film.mkv")
		indium_plugin_report.Files(task, []indium_plugin_report.File{{Path: "film.mkv", Size: Some[uint64](100), Received: Some[uint64](40),
			Ready: Some([]Tuple2[uint64, uint64]{{F0: 0, F1: 40}})}})
		indium_plugin_report.Progress(task, indium_plugin_report.Amounts{Received: Some[uint64](40), Expected: Some[uint64](100), Rate: Some[uint64](7), Phase: Some("half"),
			Info: []Tuple2[string, Any]{{F0: "peers", F1: AnyOf("3")}}})
		when(task, "priority", func(event any) { done(task, event) })
	case "work":
		indium_plugin_report.Stages(task, []indium_plugin_report.Stage{{Id: "get", Title: "Getting", Weight: 80}, {Id: "make", Title: "Making", Weight: 20}})
		indium_plugin_report.Fields(task, []Tuple2[string, indium_plugin_report.Field]{{F0: "depth", F1: indium_plugin_report.Field{Value: Some(AnyOf(4)), Enabled: Some(false), Title: Some("Deep")}}})
		from := Request{Url: setting("server") + "/film.mkv", Headers: []Tuple2[string, string]{{F0: "X-Probe", F1: "1"}}}
		indium_plugin_report.Files(task, []indium_plugin_report.File{{Path: "film.mkv", Size: Some[uint64](100), Origin: Some(from)}})
		indium_plugin_report.State(task, indium_plugin_report.MakeTaskStatusElsewhere())
		heard := List{}
		var hear func()
		hear = func() {
			if len(heard) == 4 {
				done(task, Object{"heard": heard, "idle": begin.Idle, "again": begin.Again})
				return
			}
			expect(task, "update")
			indium_plugin_report.Progress(task, indium_plugin_report.Amounts{Stage: Some("make"), Fraction: Some(0.5), UploadRate: Some[uint64](5), Phase: Some(fmt.Sprint("heard ", len(heard)))})
			when(task, "update", func(event any) {
				heard = append(heard, event)
				hear()
			})
		}
		hear()
	case "folder":
		at := func(name string) string { return filepath.Join(begin.Folder, name) }
		check(os.MkdirAll(at("sub"), 0o755))
		check(os.WriteFile(at("sub/a.txt"), []byte("hello"), 0o644))
		more, err := os.OpenFile(at("sub/a.txt"), os.O_APPEND|os.O_WRONLY, 0)
		check(err)
		_, err = more.WriteString(" there")
		check(err)
		check(more.Close())
		check(os.Rename(at("sub/a.txt"), at("b.txt")))
		text, err := os.ReadFile(at("b.txt"))
		check(err)
		info, err := os.Stat(at("b.txt"))
		check(err)
		_, old := os.Stat(at("sub/a.txt"))
		_, outside := os.ReadFile(begin.Folder + "/../outside")
		return Object{"text": string(text), "size": info.Size(), "old": old == nil, "outside": outside != nil}
	case "names":
		can := Get(indium_plugin_files.Info(Some(task)))
		check(os.MkdirAll(filepath.Join(begin.Folder, ".config"), 0o755))
		check(os.WriteFile(filepath.Join(begin.Folder, ".config/a.txt"), []byte("dot"), 0o644))
		check(os.WriteFile(filepath.Join(begin.Folder, "b.txt"), []byte("one"), 0o644))
		indium_plugin_report.Files(task, []indium_plugin_report.File{{Path: ".config/a.txt", Size: Some[uint64](3), Received: Some[uint64](3)},
			{Path: "b.txt", Size: Some[uint64](3), Received: Some[uint64](3)}})
		return Object{"colon": os.WriteFile(filepath.Join(begin.Folder, "a:b"), nil, 0o644) != nil, "own": Get(indium_plugin_files.Info(None[string]())).Mode,
			"mode": can.Mode, "names": can.Names, "forbidden": can.Forbidden, "reserved": can.Reserved, "maxName": can.MaxName}
	case "storage":
		before := Get(indium_plugin_storage.Get("k"))
		Get(indium_plugin_storage.Set("k", "v"))
		now, keys := Get(indium_plugin_storage.Get("k")), List{}
		for _, k := range Get(indium_plugin_storage.Keys()) {
			if k == "k" {
				keys = append(keys, k)
			}
		}
		Get(indium_plugin_storage.Remove("k"))
		return Object{"before": Or(before), "now": Or(now), "keys": keys, "after": Or(Get(indium_plugin_storage.Get("k"))), "full": indium_plugin_storage.Set("full", "v").Err().Name}
	case "crypto":
		sequence := func(n, from int) []byte {
			b := make([]byte, n)
			for i := range b {
				b[i] = byte(i + from)
			}
			return b
		}
		data, none := sequence(100, 0), None[uint32]()
		answer := Object{"digest": hex.EncodeToString(Get(indium_plugin_crypto.Digest("SHA-256", data))), "empty": hex.EncodeToString(Get(indium_plugin_crypto.Digest("SHA-1", nil))),
			"hmac": hex.EncodeToString(Get(indium_plugin_crypto.Hmac("SHA-512", sequence(20, 7), data)))}
		for short, cipher := range map[string]indium_plugin_crypto.Cipher{
			"cbc": {Name: "AES-CBC", Iv: sequence(16, 1), CounterLength: none, AdditionalData: None[[]byte]()},
			"ctr": {Name: "AES-CTR", Iv: bytes.Repeat([]byte{255}, 16), CounterLength: Some[uint32](32), AdditionalData: None[[]byte]()},
			"gcm": {Name: "AES-GCM", Iv: sequence(12, 0), CounterLength: none, AdditionalData: Some(sequence(3, 0))},
		} {
			cipher.Key = sequence(32, 100)
			made := Get(indium_plugin_crypto.Encrypt(cipher, data))
			answer[short] = List{hex.EncodeToString(Get(indium_plugin_crypto.Digest("SHA-1", made))), bytes.Equal(Get(indium_plugin_crypto.Decrypt(cipher, made)), data)}
			if short == "gcm" {
				made[0] ^= 1
				answer["altered"] = indium_plugin_crypto.Decrypt(cipher, made).Err().Name
			}
		}
		answer["unknown"] = indium_plugin_crypto.Digest("MD5", data).Err().Name
		return answer
	// Folders of the user's: with the functions of the handle, and with WASI's.
	case "handles":
		folder := func(id, title string, write bool) PickedFolder {
			return Get(indium_plugin_prompt.Folder(Some(task), write, false, indium_plugin_prompt.Question{Id: Some(id), Title: Some(title), Message: None[string]()})).Some()
		}
		work, again, look := folder("work", "Work", true), folder("work", "Work", true), folder("look", "Look", false)
		read := func(path string, offset uint64, length uint32) Result[[]byte, Error] { return indium_plugin_folder.Read(work.Id, path, offset, length) }
		answer := Object{"about": List{work.Kind, work.Name, work.Writable, look.Writable}, "same": work.Id == again.Id, "mode": Get(indium_plugin_folder.Info(work.Id)).Mode}
		entries := List{}
		for _, e := range Get(indium_plugin_folder.List(work.Id, "")) {
			entries = append(entries, List{e.Name, e.Folder, Or(e.Size)})
		}
		answer["list"], answer["part"] = entries, string(Get(read("sub/b.txt", 1, 2)))
		Get(indium_plugin_folder.Write(work.Id, "new/c.txt", None[uint64](), []byte("one")))
		Get(indium_plugin_folder.Write(work.Id, "new/c.txt", Some[uint64](3), []byte("two")))
		answer["written"] = string(Get(read("new/c.txt", 0, 100)))
		Get(indium_plugin_folder.Move(work.Id, "a.txt", "sub/a.txt"))
		Get(indium_plugin_folder.Make(work.Id, "empty"))
		answer["errors"] = List{nameOf(read("none", 0, 1)), nameOf(read("../out", 0, 1)), nameOf(read("link", 0, 9)), nameOf(indium_plugin_folder.Remove(work.Id, "sub")),
			nameOf(indium_plugin_folder.Remove(work.Id, "empty")), nameOf(indium_plugin_folder.Write(look.Id, "x", None[uint64](), []byte("x"))), nameOf(indium_plugin_folder.Remove(look.Id, "r.txt"))}
		at, there := Get(indium_plugin_files.Mount(work.Id)), Get(indium_plugin_files.Mount(look.Id))
		check(os.WriteFile(at+"/native.txt", []byte("from inside"), 0o644))
		inside, err := os.ReadFile(at + "/new/c.txt")
		check(err)
		seen, err := os.ReadFile(there + "/r.txt")
		check(err)
		_, moved := os.Stat(at + "/sub/a.txt")
		_, missing := os.ReadFile(at + "/none")
		answer["mounted"] = Object{"read": string(inside), "moved": moved == nil, "back": string(Get(read("native.txt", 0, 100))), "missing": os.IsNotExist(missing), "look": string(seen),
			"write": os.WriteFile(there+"/x.txt", nil, 0o644) != nil, "remove": os.Remove(there+"/r.txt") != nil}
		link, _ := os.ReadFile(at + "/link")
		answer["leaks"] = strings.Contains(string(link), "secret")
		Get(indium_plugin_files.Unmount(work.Id))
		_, gone := os.ReadFile(at + "/native.txt")
		answer["gone"], answer["still"] = gone != nil, string(Get(read("native.txt", 0, 100)))
		return answer
	// The user takes a folder back.
	case "lost":
		expect(task, "priority")
		about := indium_plugin_prompt.Question{Id: Some("work"), Title: Some("Work"), Message: None[string]()}
		work := Get(indium_plugin_prompt.Folder(Some(task), true, false, about)).Some()
		at := Get(indium_plugin_files.Mount(work.Id))
		text, err := os.ReadFile(at + "/native.txt")
		check(err)
		told(task, string(text))
		when(task, "priority", func(any) {
			_, native := os.ReadFile(at + "/native.txt")
			done(task, Object{"functions": nameOf(indium_plugin_folder.Read(work.Id, "native.txt", 0, 1)), "native": native != nil})
		})
	case "subtask":
		expect(task, "finished")
		child := Get(indium_plugin_subtasks.Create(task, indium_plugin_subtasks.Order{Files: []FileSpec{File("data.bin", setting("server")+"/data.bin")}}))
		when(task, "finished", func(event any) {
			last := event.(Object)
			done(task, Object{"engine": child.Engine, "first": State(child.State), "same": last["id"] == child.Id, "state": last["state"], "files": last["files"]})
		})
	case "refused":
		return Object{
			"scheme": nameOf(indium_plugin_subtasks.Create(task, indium_plugin_subtasks.Order{Files: []FileSpec{File("", "file:///etc/passwd")}})),
			"page":   nameOf(indium_plugin_web.Open(Some(task), indium_plugin_page.Load{Url: Some("https://elsewhere.test/")})),
			"host":   nameOf(indium_plugin_http.Fetch(indium_plugin_http.FetchRequest{Url: "https://elsewhere.test/"})),
		}
	case "page":
		expect(task, "message")
		page := Get(indium_plugin_web.Open(Some(task), indium_plugin_page.Load{Url: Some("https://a.test/page")}))
		answer := Get(indium_plugin_page.Evaluate(page.Id, "return arg.x", AnyOf(Object{"x": List{1, "two"}})))
		when(task, "message", func(event any) {
			out := event.(Object)
			out["pages"] = len(Get(indium_plugin_web.Pages(Some(task))))
			Get(indium_plugin_page.Close(page.Id))
			out["url"], out["title"], out["value"] = Or(page.Url), page.Title, Value(answer)
			out["left"] = len(Get(indium_plugin_web.Pages(Some(task))))
			done(task, out)
		})
	case "ask":
		word := []indium_plugin_prompt.Field{{Name: "word", Title: "Word", Type: "string"}}
		ask := func(question indium_plugin_prompt.Question) any {
			if form := Get(indium_plugin_prompt.Form(Some(task), word, question)); form.IsSome() {
				return Values(form.Some())
			}
			return nil
		}
		form := ask(indium_plugin_prompt.Question{Title: Some("Password"), Message: Some("Which?")})
		names := []string{"a", "b", "c"}
		chosen, files := Get(indium_plugin_prompt.Files(Some(task), []indium_plugin_prompt.Offered{{Name: "a"}, {Name: "b", Path: Some("sub"), Size: Some[uint64](3)}, {Name: "c"}})), List{}
		for _, i := range chosen.SomeOr(nil) {
			files = append(files, names[i])
		}
		return Object{"form": form, "files": files, "closed": ask(indium_plugin_prompt.Question{Title: Some("Again")})}
	case "fetch":
		response := Get(indium_plugin_http.Fetch(indium_plugin_http.FetchRequest{Url: setting("server") + "/echo?q=1", Method: Some("POST"),
			Headers: []Tuple2[string, string]{{F0: "X-Probe", F1: "yes"}}, Body: Some([]byte("body"))}))
		var kind any
		for _, header := range response.Headers {
			if strings.EqualFold(header.F0, "content-type") {
				kind = header.F1
			}
		}
		return Object{"status": response.Status, "type": kind, "body": string(response.Body)}
	case "jar":
		here := func() bool { return Get(indium_plugin_jar.Has("a.test", "sid")) }
		before := here()
		Get(indium_plugin_jar.Save("mine"))
		Get(indium_plugin_jar.Clear())
		cleared := here()
		Get(indium_plugin_jar.Load("mine"))
		list, cookies := Get(indium_plugin_jar.List()), List{}
		for _, c := range Get(indium_plugin_jar.Read("https://a.test/")) {
			cookies = append(cookies, List{c.Name, c.Value})
		}
		Get(indium_plugin_jar.Remove("mine"))
		return Object{"before": before, "cleared": cleared, "loaded": here(), "list": list, "cookies": cookies,
			"other": nameOf(indium_plugin_jar.Read("https://elsewhere.test/")), "left": append([]string{}, Get(indium_plugin_jar.List())...)}
	case "media":
		probed := Get(indium_plugin_media.Ffprobe(task, []string{"b.txt"}, None[string]()))
		run := Get(indium_plugin_media.Start(task, []string{"-i", "b.txt", "out.mp4"}, None[string]()))
		var last any
		for {
			progress := Get(indium_plugin_media.Next(run))
			if progress.IsNone() {
				break
			}
			last = Or(progress.Some().Seconds)
		}
		return Object{"probed": Value(probed), "last": last, "failed": nameOf(indium_plugin_media.Ffmpeg(task, []string{"fail"}, None[string]()))}
	case "socket":
		answer, err := dial(strings.TrimPrefix(setting("server"), "http://"))
		check(err)
		_, refused := dial("10.9.9.9:80")
		head, body, _ := strings.Cut(answer, "\r\n\r\n")
		return Object{"answer": strings.Split(head, " ")[1], "body": body, "refused": refused != nil}
	case "settings":
		expect("", "settings")
		told(task, "listening")
		when("", "settings", func(event any) {
			out := event.(Object)
			out["now"] = setting("word")
			done(task, out)
		})
	case "update":
		expect(task, "update")
		told(task, "listening")
		when(task, "update", func(event any) { done(task, event) })
	case "fail":
		Refuse("MessageError", "told you")
	case "login":
		indium_plugin_report.State(task, indium_plugin_report.MakeTaskStatusNeedsLogin(Login{Account: Some("site"), Message: Some("again")}))
	case "stop":
		told(task, "listening")
	// What goes wrong (`ProgramTests.testAComponentInTrouble`).
	case "trap":
		fmt.Fprintln(os.Stderr, "last words")
		var nothing *int
		*nothing = 1
	case "spin":
		told(task, "listening")
		for i := 0; ; i++ {
			spun = i
		}
	case "link":
		link := os.Symlink("/etc/passwd", filepath.Join(begin.Folder, "link"))
		check(os.WriteFile(filepath.Join(begin.Folder, "x"), []byte("x"), 0o644))
		_, there := os.Lstat(filepath.Join(begin.Folder, "link"))
		return Object{"link": link == nil || there == nil}
	case "sleep":
		wasi_clocks_monotonic_clock.WaitFor(uint64(50 * time.Millisecond))
		return "slept"
	// It computes, and lets the others go on now and then.
	case "breath":
		told(task, "listening")
		for i := 0; ; i++ {
			if spun = i; i%100000 == 0 {
				async.Yield()
			}
		}
	case "many":
		for i := range 3000 {
			check(os.WriteFile(filepath.Join(begin.Folder, fmt.Sprint(i)), []byte(fmt.Sprint(i)), 0o644))
		}
		var all []fs.DirEntry
		all, err := os.ReadDir(begin.Folder)
		check(err)
		return len(all)
	default:
		Refuse("Error", "no scenario "+name)
	}
	return nil
}

var spun int

// dial asks a server for /data.bin. (Go's own net has no connections on WebAssembly.)
func dial(address string) (string, error) {
	var a, b, c, d uint8
	var port uint16
	if _, err := fmt.Sscanf(address, "%d.%d.%d.%d:%d", &a, &b, &c, &d, &port); err != nil {
		return "", err
	}
	made := wasi_sockets_types.TcpSocketCreate(wasi_sockets_types.IpAddressFamily_Ipv4)
	if made.IsErr() {
		return "", fmt.Errorf("no socket: %v", made.Err().Tag())
	}
	socket := made.Ok()
	defer socket.Drop()
	to := wasi_sockets_types.MakeIpSocketAddressIpv4(wasi_sockets_types.Ipv4SocketAddress{Port: port, Address: Tuple4[uint8, uint8, uint8, uint8]{F0: a, F1: b, F2: c, F3: d}})
	if connected := socket.Connect(to); connected.IsErr() {
		return "", fmt.Errorf("refused: %v", connected.Err().Tag())
	}
	writer, reader := wasi_sockets_types.MakeStreamU8()
	sent := socket.Send(reader)
	defer sent.Drop()
	writer.WriteAll([]byte("GET /data.bin HTTP/1.0\r\nHost: probe\r\n\r\n"))
	incoming, ended := socket.Receive()
	defer incoming.Drop()
	defer ended.Drop()
	defer writer.Drop()
	var all []byte
	part := make([]byte, 4096)
	for !incoming.WriterDropped() {
		all = append(all, part[:incoming.Read(part)]...)
	}
	return string(all), nil
}
