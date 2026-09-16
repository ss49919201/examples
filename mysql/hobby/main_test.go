package main

import (
	"bytes"
	"cmp"
	"io"
	"os"
	"slices"
	"strings"
	"testing"
)

func TestFilesort(t *testing.T) {
	temp := t.TempDir()
	t.Setenv("TMPDIR", temp)
	t.Setenv("TMP", temp)
	t.Setenv("TEMP", temp)
	for _, table := range [][]row{
		nil,
		{{1, "one"}},
		{{3, "a"}, {-1, "b"}, {3, "c"}, {0, "d"}, {-1, "e"}},
		{{2, "a"}, {2, "b"}, {2, "c"}, {2, "d"}},
	} {
		want := slices.Clone(table)
		slices.SortStableFunc(want, func(a, b row) int { return cmp.Compare(a.Score, b.Score) })
		original := slices.Clone(table)
		for _, size := range []int{1, 2, 4, 5, 10} {
			var trace bytes.Buffer
			got, err := filesort(table, size, &trace)
			if err != nil || !slices.Equal(got, want) {
				t.Fatalf("table=%v buffer=%d: got=%v err=%v want=%v", table, size, got, err, want)
			}
			if !slices.Equal(table, original) {
				t.Fatal("入力テーブルが書き換わった")
			}
			if strings.Contains(trace.String(), "SPILL") != (len(table) > size) {
				t.Fatalf("buffer=%dでディスク退避の条件が不正: %s", size, &trace)
			}
			files, err := os.ReadDir(temp)
			if err != nil || len(files) != 0 {
				t.Fatalf("一時ファイルが残っている: %v, %v", files, err)
			}
		}
	}
	for _, size := range []int{0, -1} {
		if _, err := filesort(nil, size, io.Discard); err == nil {
			t.Fatalf("buffer=%dを拒否していない", size)
		}
	}
}
