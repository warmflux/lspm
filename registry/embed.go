// Package registry 把内置的 LSP 元数据编进二进制。
// 本目录下的 *.json 会在编译时内嵌；改完 json 重新编译即可生效。
// 用户可以通过 <store>/registry/*.json 按同名覆盖。
package registry

import "embed"

//go:embed *.json
var Builtin embed.FS
