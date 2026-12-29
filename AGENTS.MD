# YASSP

## 代码风格

- 若有该功能有Zig标准库，则优先使用标准库内容

## 提交规则

- 每完成一项独立改动，运行与该改动相关的验证；通过后立即在本地提交，无需等待用户另行要求。
- 一次提交只解决一个问题。将同一改动所需的代码、测试、文档和 `CHANGELOGS.MD` 条目一起提交，不把无关改动攒到最后。
- 只提交本次任务产生的内容，保留用户和其他任务已暂存或未暂存的修改。未经用户明确要求，不推送、不打标签、不发布。

## 提交格式

- 标题用 `type(scope): summary`。`type` 和 `scope` 小写；范围写实际改动的子系统，如 `desktop`、`balloon`、`shiori`、`i18n`。
- `summary` 用简短的英文过去式描述完成的改动，以小写动词开头，末尾不加句号。保留专有名词和协议名的大小写。
- 常用类型：`feat` 新功能、`fix` 修复、`perf` 性能、`refactor` 重构、`test` 测试、`docs` 文档、`style` 格式、`chore` 维护。
- 标题说清楚即可省略正文。需要交代原因、行为变化或测量结果时，空一行后用 `- ` 分条说明；有关联问题时可在对应条目末尾标注 `(#编号)`。

```text
fix(balloon): kept the balloon attached when its character moved

- Dragging the balloon changed its offset without moving the character.
- Restored that offset when the next line of dialogue appeared.
```

```text
docs(agents): documented the commit message format
```
