package lintconfig

import (
	"os"
	"slices"
	"testing"

	"gopkg.in/yaml.v3"
	"honnef.co/go/tools/simple"
	"honnef.co/go/tools/staticcheck"
	"honnef.co/go/tools/stylecheck"
)

// golangci-lint takes no "inherit", and "all" would turn on a check an upgraded staticcheck newly marks NonDefault.
var intentionalOn = []string{"ST1003", "ST1016"}

func TestStaticcheckChecksAreItsDefaults(t *testing.T) {
	t.Parallel()
	const path = "../../.golangci.yml"
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read %s: %v", path, err)
	}
	var config struct {
		Linters struct {
			Settings struct {
				Staticcheck struct {
					Checks []string `yaml:"checks"`
				} `yaml:"staticcheck"`
			} `yaml:"settings"`
		} `yaml:"linters"`
	}
	if err := yaml.Unmarshal(b, &config); err != nil {
		t.Fatalf("yaml.Unmarshal(%s) = %v, want nil", path, err)
	}
	analyzers := slices.Concat(simple.Analyzers, staticcheck.Analyzers, stylecheck.Analyzers)
	nonDefault := make(map[string]bool, len(analyzers))
	for _, a := range analyzers {
		nonDefault[a.Analyzer.Name] = a.Doc.NonDefault
	}
	for _, name := range intentionalOn {
		nd, defined := nonDefault[name]
		if !defined {
			t.Errorf("intentionalOn names %s, which no staticcheck analyzer defines; drop it from intentionalOn", name)
			continue
		}
		if !nd {
			t.Errorf("intentionalOn names %s, which staticcheck no longer marks NonDefault; drop it from intentionalOn", name)
		}
	}
	want := []string{"all", "-QF*"}
	for _, a := range analyzers {
		if a.Doc.NonDefault && !slices.Contains(intentionalOn, a.Analyzer.Name) {
			want = append(want, "-"+a.Analyzer.Name)
		}
	}
	got := config.Linters.Settings.Staticcheck.Checks
	if !slices.Equal(got, want) {
		t.Errorf(".golangci.yml's staticcheck checks are\n%q\nwant\n%q", got, want)
	}
}
