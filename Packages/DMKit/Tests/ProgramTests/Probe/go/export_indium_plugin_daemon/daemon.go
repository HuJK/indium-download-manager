package export_indium_plugin_daemon

import (
	"encoding/json"
	"strings"

	. "go.bytecodealliance.org/pkg/wit/types"
	"wit_component/indium_plugin_browser"
	. "wit_component/indium_plugin_daemon"
	"wit_component/indium_plugin_tab"
	"wit_component/indium_plugin_task"
	"wit_component/indium_plugin_tasks"
	types "wit_component/indium_plugin_types"
	. "wit_component/probe"
)

var known, states, heard = List{}, List{}, List{}

func Tasks(tasks []KnownTask) {
	known = List{}
	for _, t := range tasks {
		known = append(known, Object{"title": t.Title, "state": t.State})
	}
}

func Request(request PageRequest) (out Result[PageResponse, types.Error]) {
	defer Catch(&out)
	answer := func(status uint16, value any, headers ...Tuple2[string, string]) Result[PageResponse, types.Error] {
		body, _ := json.Marshal(value)
		return Ok[PageResponse, types.Error](PageResponse{Status: status, Headers: headers, Body: body})
	}
	switch request.Path {
	case "/api/known":
		return answer(200, Object{"known": known})
	case "/api/echo":
		var own []Tuple2[string, string]
		for _, header := range request.Headers {
			if header.F0 == "x-probe" {
				own = append(own, header)
			}
		}
		return answer(201, Object{"method": request.Method, "query": Or(request.Query), "body": string(request.Body)}, own...)
	case "/api/bytes":
		return Ok[PageResponse, types.Error](PageResponse{Status: 200, Body: []byte{0, 255, 16}})
	case "/api/create":
		at := func(name string) types.FileSpec { return File(name, "https://a.test/"+name) }
		made := Get(indium_plugin_tasks.Create(indium_plugin_tasks.Draft{Files: []types.FileSpec{at("a.bin"), at("b.bin")}, Name: Some("Made"),
			Options: []Tuple2[string, types.Any]{{F0: "depth", F1: AnyOf(2)}}, Request: Some("r1")}))
		if made.IsNone() {
			return answer(200, Object{"made": nil})
		}
		added, files, mine := Get(indium_plugin_task.Add(made.Some().Id, []types.FileSpec{at("c.bin")})), List{}, List{}
		for _, f := range Get(indium_plugin_task.Info(made.Some().Id)).Files {
			files = append(files, f.Name)
		}
		for _, t := range Get(indium_plugin_tasks.Mine()) {
			mine = append(mine, t.Title)
		}
		return answer(200, Object{"managed": made.Some().Managed, "added": len(added), "files": files, "mine": mine})
	case "/api/browser":
		tab := Get(indium_plugin_browser.Tabs())[0]
		value := Value(Get(indium_plugin_tab.Evaluate(tab.Id, "return arg", AnyOf(Object{"a": List{1}}))))
		Get(indium_plugin_browser.SetBadge("go", "3"))
		found := Get(indium_plugin_tab.Requests(tab.Id))[0]
		opened := Get(indium_plugin_browser.Open(Some("https://a.test/new"), false))
		wrong := indium_plugin_browser.Present()
		return answer(200, Object{"heard": heard, "title": tab.Title, "value": value, "opened": Or(opened.Url),
			"found": List{found.Ref, Or(found.Response.Size), Texts(found.Headers)["Referer"]}, "wrong": wrong.Err().Name,
			"records": Or(Get(indium_plugin_browser.Record("mse", None[bool]())))})
	case "/api/states":
		return answer(200, Object{"states": states})
	}
	Refuse("MessageError", "told you")
	return
}

func Task(task Summary) { states = append(states, State(task.State)) }

func Browser(event BrowserEvent) (out Result[bool, types.Error]) {
	defer Catch(&out)
	is := true
	switch event.Tag() {
	case BrowserEvent_Download:
		e := event.Download()
		heard = append(heard, List{"download", e.Ref, Or(e.Response.Type), e.Can.Reissue, e.Tab.Id})
	case BrowserEvent_Message:
		e := event.Message()
		heard = append(heard, List{"message", Value(e.Data), Or(e.Url), e.MainFrame, e.Tab.Title})
	case BrowserEvent_OpenApp:
		is = strings.HasPrefix(event.OpenApp().Url, "mail")
	default:
		is = false
	}
	return Ok[bool, types.Error](is)
}

func Answer(_ Option[string], _ Option[TaskHandle]) {}
