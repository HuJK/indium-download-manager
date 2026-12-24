// A daemon for the tests: a task that opens a page, hears from it, asks the user, and says what it got; and what a file is.
package main

import (
	"bufio"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net"
	"os"
)

type object = map[string]any

func main() {
	listener, err := net.Listen("tcp", "127.0.0.1:"+os.Getenv("INDIUM_PORT"))
	if err != nil {
		os.Exit(1)
	}
	for {
		conn, err := listener.Accept()
		if err != nil {
			continue
		}
		serve(conn)
	}
}

func serve(conn net.Conn) {
	defer conn.Close()
	out := json.NewEncoder(conn)
	lines := bufio.NewScanner(conn)
	lines.Buffer(make([]byte, 64*1024), 8<<20)
	var task, asked, name any
	for lines.Scan() {
		var m object
		if json.Unmarshal(lines.Bytes(), &m) != nil {
			continue
		}
		payload, _ := m["payload"].(object)
		switch {
		case m["type"] == "call" && m["method"] == "add":
			params, _ := m["params"].(object)
			request, _ := params["request"].(object)
			file, _ := request["file"].(object)
			if file == nil {
				_ = out.Encode(object{"type": "reply", "id": m["id"], "result": true})
				continue
			}
			asked, name = m["id"], file["name"]
			_ = out.Encode(object{"type": "call", "id": 3, "method": "handle", "params": object{"handle": file["handle"], "method": "read", "offset": 2, "length": 3}})
		case m["type"] == "reply" && m["id"] == 3.0:
			text, _ := m["result"].(string)
			data, _ := base64.StdEncoding.DecodeString(text)
			_ = out.Encode(object{"type": "reply", "id": asked, "result": object{"files": []object{{"name": name}, {"name": string(data)}}}})
		case m["event"] == "start":
			task = payload["task"]
			_ = out.Encode(object{"type": "call", "id": 1, "method": "web", "params": object{"task": task, "action": "open", "url": "https://a.test/"}})
		case m["event"] == "page" && payload["type"] == "message":
			_ = out.Encode(object{"type": "call", "id": 2, "method": "prompt", "params": object{"task": task, "action": "ask", "kind": "form", "title": payload["data"],
				"fields": []object{{"name": "a", "title": "A", "type": "string"}}}})
		case m["type"] == "reply" && m["id"] == 2.0:
			result, _ := m["result"].(object)
			_ = out.Encode(object{"type": "op", "op": "save", "args": object{"task": task, "value": result["value"]}})
			_ = out.Encode(object{"type": "op", "op": "progress", "args": object{"task": task, "phase": fmt.Sprint("answered ", m["error"])}})
		case m["type"] == "reply" && m["error"] != nil:
			_ = out.Encode(object{"type": "op", "op": "progress", "args": object{"task": task, "phase": fmt.Sprint(m["error"])}})
		}
	}
}
