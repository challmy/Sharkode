# Sharkode 的 ICE 选路扩展

`agent.go` 中的 `pingAllCandidates` 在本地网络启用 `PaceInitialChecks` 且正在建连时，对尚未收到认证请求的候选对，首包立即发送，接下来的常规检查间隔至少 90 毫秒，第 9 次后至少 190 毫秒，第 13 次后至少 390 毫秒，第 18 次后至少 550 毫秒。内置服务将 MaxBindingRequests 从 12 调至 20，未调整自定义服务。升级时用 `TestNATLab/primary-recovery` 与 `TestNATLab/primary-retry-recovery` 验证首轮和完整重试的短时断网恢复。

此目录保留 [Pion ICE v4.4.9](https://github.com/pion/ice/tree/v4.4.9) 的非测试 Go 源文件、模块描述和 MIT 许可证。Peer 和 Windows 两个主模块都用 replace 指向这里。Go 的依赖模块不能替主模块指定 replace。

`selection.go` 中的两个提名入口在首次连接时通过 initialChoice 检查本机选定的偏好，保留原生 ICE 的有效性检查。正常的全自动模式不等待手动线路。在控制方已连接且启用自动重新提名时，若网络对象实现 `PathPolicy`，则每轮保活后交给它决定额外检查哪些候选对。新增的 `path_policy.go` 在 ICE 事件循环内生成只读统计快照，并通过 Pion 原有的检查、认证和提名流程执行建议。策略不能指定新地址。只有检查成功的候选对能被提名。没有自定义策略的网络仍使用 Pion 默认行为。

`gather.go` 对独立 UDP 套接字查询本地网络的 `ShortSTUNRetry` 策略。`internal/stun/stun.go` 仅对自有主站采用 150 毫秒初始间隔，按 0、150、450、900、1500 毫秒重发。首轮 1.2 秒最多发 4 次，完整重试 2.1 秒最多发 5 次。其他地址沿用默认节奏。每次发送前检查截止时间，避免在最后一次定时器与上下文同时到期时发出无效请求。

完整探测取得临时 UDP 映射后，`gather.go` 允许从已配置站点选择一个备用验证地址。`internal/stun/stun.go` 在同一套接字第四次主站探测时额外发送至多一个独立请求。两条事务按来源和编号分别校验，共用原有截止时间。普通探测不启用备用验证。

`agent.go` 在主动拨号前检查上级 `backup_tcp.go` 的接口、对端范围和次数限制。`active_tcp.go` 限制拨号时间和缓冲，`tcp_mux.go` 的会话监听要求首包对应已注册的 ICE 用户名。合并上游时还应运行 `go test -race -tags natlab ./...` 覆盖 TCP 控制和视频、撤销授权与备用映射验证。

业务策略在上级目录的 `peer.go`、`path.go` 与 `route_network.go`。升级上游时应保留本地选路、映射验证和首轮重传的扩展。复核候选 ID、RTT 统计、检查间隔与提名回执语义，运行对应版本的上游 Renomination 测试和以下仓库测试。

```sh
(cd Peer && go test -race ./...)
(cd Peer && go test -race -tags natlab -run '^TestNATLab$' .)
bash Tests/windows.sh
bash Tests/direct-probe.sh
python3 Tests/route_handoff.py
bash Tools/build-peer.sh
bash Android/build-preview.sh
```

在已启动的独立安卓模拟器上可运行 `Tests/AndroidPeer/run.sh`。Apple 需在重新生成 SharkPeer.xcframework 后构建移动端和 Mac 端。安卓的原生库缓存键已包括此目录的代码和模块文件。
