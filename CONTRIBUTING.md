# 参与 Sharkode

[English](#english)

## 反馈问题

请先搜索已有的 Issue。如果有人报告过相同问题，请在原帖补充复现条件。新问题请在 [GitHub](https://github.com/challmy/Sharkode/issues/new/choose) 或 [Gitee](https://gitee.com/tyro-ch/sharkode-community/issues) 任选一处提交。

请写明最短复现步骤、期望结果和实际结果。遇到连接问题时，请同时注明手机或平板端和电脑端的 Sharkode 版本，以及使用的网络类型（例如 Wi-Fi 或移动数据）。请勿在公开报告中填写 IP 地址、网络名称或其他网络标识。

## 第一次参与

建议从一个能复现的小问题开始。使用与贡献范围见[个人非商业许可](LICENSE.md)。

提交 PR 前，请逐项核对以下内容。

- 说明改动范围、原因、验证方法和未测试的平台。
- 修改 Go 代码时，在每个受影响的 Go 模块目录运行 `go test ./...`。
- 修改界面时，附上脱敏后的修改前后对比图，并注明测试设备型号。
- 同步更新 [CHANGELOG.md](CHANGELOG.md)。
- 请勿提交账号信息、签名文件、真实用户数据或编译产物。

## 报告安全问题

发现可能造成未授权访问、数据泄露或账号风险的问题，请私下发邮件给 [TYRO](mailto:chtyro@icloud.com)，不要在公开讨论中提供复现凭据、网络地址、配对码或未脱敏日志。

## English

### Reporting a problem

Search existing issues first. If someone has already reported the problem, add your reproduction details to that thread. For a new issue, use either [GitHub](https://github.com/challmy/Sharkode/issues/new/choose) or [Gitee](https://gitee.com/tyro-ch/sharkode-community/issues). Please file it only once.

Give the shortest steps to reproduce the problem, what you expected, and what happened. For connection issues, include the Sharkode versions on both your phone or tablet and your computer, along with the network type (for example, Wi-Fi or mobile data). Do not include IP addresses, network names, or other network identifiers in public reports.

### Your first contribution

Start with a small problem you can reproduce. See the [personal noncommercial license](LICENSE.md) for the terms that apply to use and contributions.

Before opening a pull request, check the following items.

- Explain what changed, why, how you verified it, and which platforms you haven't tested.
- For Go changes, run `go test ./...` in each affected Go module directory.
- For UI changes, attach redacted before-and-after screenshots and specify the test device model.
- Update [CHANGELOG.md](CHANGELOG.md).
- Keep account information, signing files, real user data, and build artifacts out of your submission.

### Reporting a security issue

If a problem could allow unauthorized access, expose data, or put accounts at risk, email [TYRO](mailto:chtyro@icloud.com) privately. Never post credentials used to reproduce the problem, network addresses, pairing codes, or unredacted logs in public discussions.
