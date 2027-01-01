package db

import (
	"errors"
	"fmt"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestTaskTemplateCRUDAndNormalizedUniqueness(t *testing.T) {
	d, err := Open(testDSN(t))
	if err != nil {
		SkipPGUnavailable(t, err)
	}
	// Registered FIRST so it runs LAST, after the row cleanup below.
	t.Cleanup(func() { d.Close() })

	suffix := time.Now().UnixNano()
	name := fmt.Sprintf("Template %d", suffix)
	created, err := d.CreateTaskTemplate(TaskTemplateInput{
		Name:        "  " + strings.ReplaceAll(name, " ", "   ") + "  ",
		Description: "  initial description  ",
		Goal:        "  initial goal  ",
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_, err := d.DeleteTaskTemplate(created.ID)
		cleanupErr(t, "template", err)
	})
	if created.Name != name || created.Description != "initial description" || created.Goal != "initial goal" {
		t.Fatalf("template was not normalized: %+v", created)
	}

	if _, err := d.CreateTaskTemplate(TaskTemplateInput{
		Name: strings.ToUpper(name), Description: "duplicate", Goal: "duplicate",
	}); !errors.Is(err, ErrTaskTemplateNameConflict) {
		t.Fatalf("duplicate create error = %v, want %v", err, ErrTaskTemplateNameConflict)
	}

	got, err := d.GetTaskTemplate(created.ID)
	if err != nil || got == nil || got.Name != name {
		t.Fatalf("GetTaskTemplate = %+v, %v", got, err)
	}
	listed, err := d.ListTaskTemplates()
	if err != nil {
		t.Fatal(err)
	}
	found := false
	for _, template := range listed {
		if template.ID == created.ID {
			found = true
			break
		}
	}
	if !found {
		t.Fatalf("created template %d missing from list", created.ID)
	}

	updatedName := name + " updated"
	updated, err := d.UpdateTaskTemplate(created.ID, TaskTemplateInput{
		Name: updatedName, Description: "new description", Goal: "new goal",
	})
	if err != nil {
		t.Fatal(err)
	}
	if updated.Name != updatedName || updated.Description != "new description" || updated.Goal != "new goal" {
		t.Fatalf("unexpected updated template: %+v", updated)
	}

	if _, err := d.CreateTaskTemplate(TaskTemplateInput{Name: "", Description: "x", Goal: "y"}); !errors.Is(err, ErrTaskTemplateInvalid) {
		t.Fatalf("empty name error = %v, want %v", err, ErrTaskTemplateInvalid)
	}
	deleted, err := d.DeleteTaskTemplate(created.ID)
	if err != nil || !deleted {
		t.Fatalf("DeleteTaskTemplate = %v, %v", deleted, err)
	}
	deleted, err = d.DeleteTaskTemplate(created.ID)
	if err != nil || deleted {
		t.Fatalf("second DeleteTaskTemplate = %v, %v", deleted, err)
	}
}

func TestTaskTemplateDisjointPatchesCompose(t *testing.T) {
	d, err := Open(testDSN(t))
	if err != nil {
		SkipPGUnavailable(t, err)
	}
	// Registered FIRST so it runs LAST, after the row cleanup below.
	t.Cleanup(func() { d.Close() })

	created, err := d.CreateTaskTemplate(TaskTemplateInput{
		Name:        fmt.Sprintf("Concurrent template %d", time.Now().UnixNano()),
		Description: "initial description",
		Goal:        "initial goal",
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_, err := d.DeleteTaskTemplate(created.ID)
		cleanupErr(t, "template", err)
	})

	description := "description from concurrent patch"
	goal := "goal from concurrent patch"
	start := make(chan struct{})
	errs := make(chan error, 2)
	var wg sync.WaitGroup
	for _, patch := range []TaskTemplatePatch{{Description: &description}, {Goal: &goal}} {
		patch := patch
		wg.Go(func() {
			<-start
			_, err := d.PatchTaskTemplate(created.ID, patch)
			errs <- err
		})
	}
	close(start)
	wg.Wait()
	close(errs)
	for err := range errs {
		if err != nil {
			t.Fatal(err)
		}
	}

	got, err := d.GetTaskTemplate(created.ID)
	if err != nil {
		t.Fatal(err)
	}
	if got == nil || got.Description != description || got.Goal != goal {
		t.Fatalf("disjoint patches lost an update: %+v", got)
	}
}

func TestNormalizeTaskTemplateTextLimit(t *testing.T) {
	if MaxTaskTemplateTextRunes != 32000 {
		t.Fatalf("MaxTaskTemplateTextRunes = %d, want 32000", MaxTaskTemplateTextRunes)
	}
	atLimit := strings.Repeat("a", MaxTaskTemplateTextRunes)
	if _, _, err := normalizeTaskTemplateInput(TaskTemplateInput{
		Name: "valid", Description: atLimit, Goal: atLimit,
	}); err != nil {
		t.Fatalf("input at limit rejected: %v", err)
	}
	overLimit := atLimit + "b"
	for _, tc := range []struct {
		name string
		in   TaskTemplateInput
	}{
		{"description", TaskTemplateInput{Name: "valid", Description: overLimit, Goal: "ok"}},
		{"goal", TaskTemplateInput{Name: "valid", Description: "ok", Goal: overLimit}},
	} {
		if _, _, err := normalizeTaskTemplateInput(tc.in); !errors.Is(err, ErrTaskTemplateInvalid) {
			t.Fatalf("%s over limit err = %v, want %v", tc.name, err, ErrTaskTemplateInvalid)
		}
	}
	if _, _, err := normalizeTaskTemplatePatch(TaskTemplatePatch{Goal: &atLimit}); err != nil {
		t.Fatalf("patch at limit rejected: %v", err)
	}
	if _, _, err := normalizeTaskTemplatePatch(TaskTemplatePatch{Goal: &overLimit}); !errors.Is(err, ErrTaskTemplateInvalid) {
		t.Fatalf("patch over limit err = %v, want %v", err, ErrTaskTemplateInvalid)
	}
}
