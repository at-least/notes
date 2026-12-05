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

// golangci-lint takes no "inherit", so .golangci.yml writes staticcheck's defaults as "all" less the quick fixes,
// less each check honnef marks NonDefault: this fails when an upgraded staticcheck marks another check NonDefault,
// which "all" would otherwise turn on. intentionalOn names the NonDefault checks the style file turns on anyway
// (go.md decision 8). The list is honest in both directions: a NonDefault check missing from intentionalOn fails the
// test (the config would turn it off), and a name here that staticcheck stops marking NonDefault — or stops defining
// — fails it too, because the entry would then guard nothing.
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
