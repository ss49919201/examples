package main

import (
	"fmt"
	"strconv"
)

type List[T any] struct {
	values []T
}

func (l *List[T]) Head() T {
	return l.values[0]
}

func (l *List[T]) Map[S any](f func(t T) S) *List[S] {
	result := make([]S, 0, len(l.values))
	for _, v := range l.values {
		result = append(result, f(v))
	}
	return &List[S]{result}
}

func main() {
	l := List[int]{[]int{0, 1, 2}}
	fmt.Println(l)
	fmt.Println(l.Map(func(t int) string {
		return strconv.Itoa(t * 10)
	}))
}
