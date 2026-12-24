// The `indium` imports of Indium's WASM environment (docs/architecture.md, "WASM environment"): every
// message is UTF-8 JSON. next waits for the app's next message, poll does not wait, call sends a
// request and gets its answer, result fetches what did not fit the buffer.
package main

import (
	"encoding/json"
	"errors"
	"unsafe"
)

//go:wasmimport indium next
func indiumNext(buf unsafe.Pointer, capacity uint32) uint32

//go:wasmimport indium poll
func indiumPoll(buf unsafe.Pointer, capacity uint32) uint32

//go:wasmimport indium call
func indiumCall(req unsafe.Pointer, reqLen uint32, buf unsafe.Pointer, capacity uint32) uint32

//go:wasmimport indium result
func indiumResult(buf unsafe.Pointer, capacity uint32) uint32

var buffer = make([]byte, 64<<10)

// fetched copies an answer of n bytes, asking for it again when it did not fit.
func fetched(n uint32) []byte {
	if int(n) > len(buffer) {
		buffer = make([]byte, n)
		n = indiumResult(unsafe.Pointer(&buffer[0]), uint32(len(buffer)))
	}
	return append([]byte(nil), buffer[:n]...)
}

// Message is what the app sends: start, update, stop, child; or call, which wants a Reply.
type Message struct {
	Type       string            `json:"type"`
	ID         int               `json:"id"`
	Method     string            `json:"method"`
	Task       string            `json:"task"`
	Descriptor Descriptor        `json:"descriptor"`
	Saved      json.RawMessage   `json:"saved"`
	Children   []Child           `json:"children"`
	Options    map[string]any    `json:"options"`
	Texts      map[string]string `json:"texts"`
	Reason     string            `json:"reason"`
	Event      string            `json:"event"`
	Child      Child             `json:"child"`
}

type Descriptor struct {
	Name     string            `json:"name"`
	Requests []json.RawMessage `json:"requests"`
}

// Child is a subtask: a download the app does for this task, on one of its own engines.
type Child struct {
	ID       string `json:"id"`
	Engine   string `json:"engine"`
	State    string `json:"state"`
	Received int64  `json:"received"`
	Expected *int64 `json:"expected"`
	Files    []File `json:"files"`
	Error    string `json:"error"`
}

func decode(data []byte) Message {
	var m Message
	_ = json.Unmarshal(data, &m)
	return m
}

// Next waits for the app's next message.
func Next() Message {
	return decode(fetched(indiumNext(unsafe.Pointer(&buffer[0]), uint32(len(buffer)))))
}

// Poll returns the next message if one is waiting.
func Poll() (Message, bool) {
	n := indiumPoll(unsafe.Pointer(&buffer[0]), uint32(len(buffer)))
	if n == 0 {
		return Message{}, false
	}
	return decode(fetched(n)), true
}

// Call sends a request ({"op": ...}) and returns the answer.
func Call(request map[string]any) (json.RawMessage, error) {
	data, err := json.Marshal(request)
	if err != nil {
		return nil, err
	}
	answer := fetched(indiumCall(unsafe.Pointer(&data[0]), uint32(len(data)), unsafe.Pointer(&buffer[0]), uint32(len(buffer))))
	var failed struct {
		Error *string `json:"error"`
	}
	if json.Unmarshal(answer, &failed) == nil && failed.Error != nil {
		return nil, errors.New(*failed.Error)
	}
	return answer, nil
}

// Reply answers a call.
func Reply(id int, result any) { _, _ = Call(map[string]any{"op": "reply", "id": id, "result": result}) }

func Progress(received int64, expected int64, phase string) {
	request := map[string]any{"op": "progress", "received": received, "phase": phase}
	if expected >= 0 {
		request["expected"] = expected
	}
	_, _ = Call(request)
}

type File struct {
	Path     string `json:"path"`
	Size     int64  `json:"size"`
	Received int64  `json:"received"`
}

func Files(files []File) { _, _ = Call(map[string]any{"op": "files", "files": files}) }

func Completed() { _, _ = Call(map[string]any{"op": "state", "state": "completed"}) }

func Failed(message string) { _, _ = Call(map[string]any{"op": "state", "failed": message}) }

func Save(value any) { _, _ = Call(map[string]any{"op": "save", "value": value}) }

// Create makes a subtask that fetches request into file (in the task folder), also in the background.
func Create(request json.RawMessage, file string) (string, error) {
	answer, err := Call(map[string]any{"op": "create", "files": []any{map[string]any{"name": file, "request": request}}})
	if err != nil {
		return "", err
	}
	var out struct {
		ID string `json:"id"`
	}
	err = json.Unmarshal(answer, &out)
	return out.ID, err
}
