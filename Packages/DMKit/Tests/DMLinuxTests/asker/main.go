// A daemon for the tests: a task that opens a page, hears from it, asks the user, and says what it got; and what a file is.
package main

import (
	"bufio"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"strconv"
)

type object = map[string]any

func main() {
	port, _ := strconv.Atoi(os.Getenv("INDIUM_PORT"))
	accept, err := listenVsock(uint32(port))
	for err == nil {
		var conn *os.File
		if conn, err = accept(); err == nil {
			serve(conn)
		}
	}
	fmt.Fprintln(os.Stderr, err)
	os.Exit(1)
}

func serve(conn *os.File) {
	defer conn.Close()
	out := json.NewEncoder(conn)
	lines := bufio.NewScanner(conn)
	lines.Buffer(make([]byte, 64*1024), 8<<20)
	call := func(id any, method string, params object) {
		_ = out.Encode(object{"type": "call", "id": id, "method": method, "params": params})
	}
	reply := func(id, result any) { _ = out.Encode(object{"type": "reply", "id": id, "result": result}) }
	var task, asked, name any
	for lines.Scan() {
		var m object
		if json.Unmarshal(lines.Bytes(), &m) != nil {
			continue
		}
		params, _ := m["params"].(object)
		switch {
		case m["method"] == "engine.add":
			offer, _ := params["offer"].(object)
			file, _ := offer["file"].(object)
			if file == nil {
				reply(m["id"], "asIs")
				continue
			}
			asked, name = m["id"], file["name"]
			call(3, "picked.read", object{"handle": file["handle"], "offset": 2, "length": 3})
		case m["type"] == "reply" && m["id"] == 3.0:
			text, _ := m["result"].(string)
			data, _ := base64.StdEncoding.DecodeString(text)
			reply(asked, object{"files": object{"files": []object{{"name": name}, {"name": string(data)}}}})
		case m["method"] == "engine.start":
			begin, _ := params["begin"].(object)
			task = begin["task"]
			call(1, "web.open", object{"task": task, "options": object{"url": "https://a.test/"}})
		case m["method"] == "engine.page":
			detail, _ := params["detail"].(object)
			if message, _ := detail["message"].(object); message != nil {
				call(2, "prompt.form", object{"task": task, "question": object{"title": message["data"]},
					"fields": []object{{"name": "a", "title": "A", "type": "string"}}})
			}
		case m["type"] == "reply" && m["id"] == 2.0:
			call(nil, "report.save", object{"task": task, "value": m["result"]})
			call(nil, "report.progress", object{"task": task, "progress": object{"phase": fmt.Sprint("answered ", m["error"])}})
		case m["type"] == "reply" && m["error"] != nil:
			call(nil, "report.progress", object{"task": task, "progress": object{"phase": fmt.Sprint(m["error"])}})
		}
	}
}
