// The `indium` imports of Indium's WASM environment (docs/architecture.md, "WASM 環境"): every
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

// Message is what the app sends: start, update, stop, transfer.
type Message struct {
	Type       string           `json:"type"`
	Task       string           `json:"task"`
	Descriptor Descriptor       `json:"descriptor"`
	Saved      json.RawMessage  `json:"saved"`
	Transfers  []TransferStatus `json:"transfers"`
	Options    map[string]any   `json:"options"`
	Reason     string           `json:"reason"`
	Event      string           `json:"event"`
	ID         string           `json:"id"`
	File       string           `json:"file"`
	Received   int64            `json:"received"`
	Expected   *int64           `json:"expected"`
	Error      string           `json:"message"`
}

type Descriptor struct {
	Name     string            `json:"name"`
	Requests []json.RawMessage `json:"requests"`
}

type TransferStatus struct {
	ID       string `json:"id"`
	File     string `json:"file"`
	Phase    string `json:"phase"`
	Received int64  `json:"receivedBytes"`
	Expected *int64 `json:"expectedBytes"`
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

// Transfer asks the app to fetch request into file (in the task folder) in the background.
func Transfer(request json.RawMessage, file string) (string, error) {
	answer, err := Call(map[string]any{"op": "transfer", "request": request, "file": file})
	if err != nil {
		return "", err
	}
	var out struct {
		ID string `json:"id"`
	}
	err = json.Unmarshal(answer, &out)
	return out.ID, err
}
