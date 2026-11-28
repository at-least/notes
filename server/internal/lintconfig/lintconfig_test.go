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
// (go.md decision 8); a name here that staticcheck stops marking NonDefault fails the test, so the list stays
// honest.
var intentionalOn = []string{"ST1003", "ST1016"}

func TestStaticcheckChecksAreItsDefaults(t *testing.T) {
	t.Parallel()
	b, err := os.ReadFile("../../.golangci.yml")
	if err != nil {
		t.Fatal(err)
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
		t.Fatal(err)
	}
	want := []string{"all", "-QF*"}
	for _, a := range slices.Concat(simple.Analyzers, staticcheck.Analyzers, stylecheck.Analyzers) {
		if a.Doc.NonDefault && !slices.Contains(intentionalOn, a.Analyzer.Name) {
			want = append(want, "-"+a.Analyzer.Name)
		}
	}
	got := config.Linters.Settings.Staticcheck.Checks
	if !slices.Equal(got, want) {
		t.Errorf(".golangci.yml's staticcheck checks are\n%q\nwant\n%q", got, want)
	}
}
