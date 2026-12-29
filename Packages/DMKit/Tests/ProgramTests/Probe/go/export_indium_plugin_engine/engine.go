package export_indium_plugin_engine

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"

	. "go.bytecodealliance.org/pkg/wit/types"
	. "wit_component/indium_plugin_engine"
	"wit_component/indium_plugin_file"
	"wit_component/indium_plugin_files"
	"wit_component/indium_plugin_report"
	"wit_component/indium_plugin_storage"
	types "wit_component/indium_plugin_types"
	. "wit_component/probe"
)

type Done = Result[Unit, types.Error]

func Add(offer Offer, _ []Tuple2[string, types.Any]) (out Result[Answer, types.Error]) {
	defer Catch(&out)
	answer := MakeAnswerAsIs()
	if offer.File.IsSome() {
		file := offer.File.Some()
		part, at := Get(indium_plugin_file.Read(file.Id, 2, 3)), Get(indium_plugin_files.Mount(file.Id))
		native, _ := os.ReadFile(at)
		kept := os.WriteFile(at, nil, 0o644) != nil && os.Remove(at) != nil
		whole := File(file.Name, "")
		whole.Size = Some(file.Size)
		return Ok[Answer, types.Error](MakeAnswerFiles(Listing{Files: []types.FileSpec{whole, File(string(part), ""), File(fmt.Sprintf("%s %v", native, kept), "")}}))
	}
	switch Host(offer.Url.SomeOr("")) {
	case "no":
		answer = MakeAnswerNo()
	case "list":
		a, b := File("a.bin", ""), File("b.bin", "")
		a.Size, a.Request = Some[uint64](5), Some(types.Request{Url: "https://a.test/a.bin", Headers: []Tuple2[string, string]{{F0: "X-Probe", F1: "1"}}})
		b.Path, b.Labels = Some("sub"), []Tuple2[string, string]{{F0: "n", F1: "1"}}
		answer = MakeAnswerFiles(Listing{Name: Some("Album"), Files: []types.FileSpec{a, b}})
	case "login":
		answer = MakeAnswerNeedsLogin(types.Login{Account: Some("site"), Message: Some("sign in")})
	case "settings":
		answer = MakeAnswerNeedsSettings(None[string]())
	case "message":
		Refuse("MessageError", "told you")
	}
	return Ok[Answer, types.Error](answer)
}

func Start(begin Begin) (out Done) {
	defer Catch(&out)
	if begin.Done {
		return
	}
	if value := Scenario(begin); value != nil {
		indium_plugin_report.Save(begin.Task, AnyOf(value))
		indium_plugin_report.State(begin.Task, indium_plugin_report.MakeTaskStatusCompleted())
	}
	return
}

func Update(task string, change Change, _ []TaskFile) (out Done) {
	defer Catch(&out)
	switch change.Tag() {
	case Change_Options:
		Came(task, "update", Object{"options": Values(change.Options())})
	case Change_Action:
		indium_plugin_storage.Set("action", change.Action())
		Came(task, "update", "action "+change.Action())
	case Change_LeftOut:
		Came(task, "update", "leftOut "+strings.Join(change.LeftOut(), ","))
	case Change_Renamed:
		Came(task, "update", "renamed "+change.Renamed().From+" "+change.Renamed().To)
	case Change_Again:
		Came(task, "update", "again "+strings.Join(change.Again(), ","))
	}
	return
}

func Child(task string, news ChildNews, child types.Subtask) (out Done) {
	defer Catch(&out)
	if news == ChildNews_Finished {
		files := List{}
		for _, f := range child.Files {
			files = append(files, Object{"path": f.Path, "size": Or(f.Size), "received": f.Received})
		}
		Came(task, "finished", Object{"id": child.Id, "state": State(child.State), "files": files})
	}
	return
}

func Page(task Option[string], _ types.Page, detail PageDetail) (out Done) {
	defer Catch(&out)
	if detail.Tag() == PageDetail_Message {
		message := detail.Message()
		Came(task.SomeOr(""), "message", Object{"data": Value(message.Data), "from": Or(message.Url), "mainFrame": message.MainFrame})
	}
	return
}

func Priority(task string, files []WantedFile) (out Done) {
	defer Catch(&out)
	event := List{}
	for _, f := range files {
		ranges, times := List{}, List{}
		for _, r := range f.Ranges {
			ranges = append(ranges, List{r.F0, r.F1})
		}
		for _, t := range f.Times {
			times = append(times, List{t.F0, t.F1})
		}
		event = append(event, Object{"path": f.Path, "rank": f.Rank, "ranges": ranges, "times": times})
	}
	Came(task, "priority", event)
	return
}

func Stop(_ string, reason StopReason) {
	why := []string{"pause", "background", "cancel"}[reason.Tag()]
	if reason.Tag() == StopReason_Cancel {
		gone := reason.Cancel()
		saved, _ := json.Marshal(Or(gone.Saved))
		why = fmt.Sprint("cancel ", gone.DeleteFiles, " ", gone.Descriptor.Some().Requests[0].Url, " ", string(saved))
	}
	indium_plugin_storage.Set("stopped", why)
}

func Settings(settings []Tuple2[string, types.Any], changed []string) {
	Came("", "settings", Object{"word": Values(settings)["word"], "changed": changed})
}
