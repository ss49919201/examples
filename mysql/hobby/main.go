// filesortの「ソートキーと行位置を並べ替え、元の行を取得する」方式の模型。
package main

import (
	"cmp"
	"container/heap"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"slices"
)

type row struct {
	Score int
	Name  string
}

// RowIDは元のテーブル（スライス）内の位置。Nameはバッファに入れない。
type record struct {
	Key   int
	RowID int
}

func compare(a, b record) int {
	if order := cmp.Compare(a.Key, b.Key); order != 0 {
		return order
	}
	return cmp.Compare(a.RowID, b.RowID)
}

// 各run（ソート済みファイル）の先頭だけを最小ヒープで管理する。
type cursor struct {
	record record
	reader *json.Decoder
	run    int
}

type mergeQueue []cursor

func (q mergeQueue) Len() int           { return len(q) }
func (q mergeQueue) Less(i, j int) bool { return compare(q[i].record, q[j].record) < 0 }
func (q mergeQueue) Swap(i, j int)      { q[i], q[j] = q[j], q[i] }
func (q *mergeQueue) Push(value any)    { *q = append(*q, value.(cursor)) }
func (q *mergeQueue) Pop() any {
	last := len(*q) - 1
	value := (*q)[last]
	*q = (*q)[:last]
	return value
}

func filesort(table []row, bufferRows int, trace io.Writer) ([]row, error) {
	if bufferRows <= 0 {
		return nil, fmt.Errorf("buffer-rowsは1以上にしてください")
	}
	var directory string
	if len(table) > bufferRows {
		var err error
		directory, err = os.MkdirTemp("", "filesort-")
		if err != nil {
			return nil, err
		}
		defer os.RemoveAll(directory)
	}

	result := make([]row, 0, len(table))
	fetch := func(r record) {
		value := table[r.RowID]
		fmt.Fprintf(trace, "FETCH rowid=%d → score=%d name=%s\n", r.RowID, value.Score, value.Name)
		result = append(result, value)
	}
	buffer := make([]record, 0, min(bufferRows, len(table)))
	var queue mergeQueue
	for start := 0; start < len(table); {
		buffer = buffer[:0]
		for start < len(table) && len(buffer) < bufferRows {
			r := record{Key: table[start].Score, RowID: start}
			buffer = append(buffer, r)
			fmt.Fprintf(trace, "SCAN  rowid=%d → (key=%d, rowid=%d)をバッファへ\n", start, r.Key, r.RowID)
			start++
		}
		slices.SortFunc(buffer, compare)
		fmt.Fprintf(trace, "SORT  バッファを(key, rowid)順に整列: %v\n", buffer)
		if directory == "" {
			fmt.Fprintln(trace, "MEMORY 全件が収まるため、一時ファイルは不要")
			for _, r := range buffer {
				fetch(r)
			}
			return result, nil
		}

		file, err := os.CreateTemp(directory, "run-*")
		if err != nil {
			return nil, err
		}
		defer file.Close()
		writer := json.NewEncoder(file)
		for _, r := range buffer {
			if err := writer.Encode(r); err != nil {
				return nil, err
			}
		}
		if _, err := file.Seek(0, io.SeekStart); err != nil {
			return nil, err
		}
		head := cursor{reader: json.NewDecoder(file), run: len(queue)}
		if err := head.reader.Decode(&head.record); err != nil {
			return nil, err
		}
		queue = append(queue, head)
		fmt.Fprintf(trace, "SPILL run=%d に%d件を書き出す\n", head.run, len(buffer))
	}

	// ponytail: 全runを同時に開く小規模教材。大量のrunには多段マージを使う。
	fmt.Fprintf(trace, "MERGE %d個のrunの先頭を最小ヒープへ（一時ファイルは終了時に削除）\n", len(queue))
	heap.Init(&queue)
	for queue.Len() > 0 {
		head := heap.Pop(&queue).(cursor)
		fmt.Fprintf(trace, "MERGE 最小の(key=%d, rowid=%d)をrun=%dから取り出す\n",
			head.record.Key, head.record.RowID, head.run)
		fetch(head.record)
		err := head.reader.Decode(&head.record)
		if err == io.EOF {
			fmt.Fprintf(trace, "MERGE run=%dは読み終わり\n", head.run)
			continue
		}
		if err != nil {
			return nil, err
		}
		fmt.Fprintf(trace, "MERGE run=%dの次の先頭%vをヒープへ\n", head.run, head.record)
		heap.Push(&queue, head)
	}
	return result, nil
}

func main() {
	bufferRows := flag.Int("buffer-rows", 4, "ソートバッファに入る行数")
	flag.Parse()
	table := []row{
		{42, "alice"}, {7, "bob"}, {19, "carol"}, {7, "dave"},
		{31, "eve"}, {3, "frank"}, {25, "grace"}, {12, "heidi"},
		{9, "ivan"}, {31, "judy"}, {1, "ken"}, {16, "lucy"},
	}
	fmt.Printf("入力: %v\nORDER BY score, rowid / buffer-rows=%d\n\n", table, *bufferRows)
	result, err := filesort(table, *bufferRows, os.Stdout)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	fmt.Printf("\n取得結果: %v\n", result)
}
