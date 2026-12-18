# 双 Kind 集群 Thanos 最小化验证设计

## 目标

使用两个完全隔离的 Kind 集群，验证多集群指标采集、双 OSS 分片、统一 PromQL 查询、分片故障隔离和单活跃 Compactor。

不接入任何现有集群、监控平台、云账号或真实 OSS。MinIO 模拟对象存储，凭据在测试环境内随机生成。

## 集群与分片

| 项目 | Kind A | Kind B |
|---|---|---|
| 集群角色 | 业务集群 + 中心查询与存储 | 业务集群 |
| Namespace | `monitoring` | `monitoring` |
| `biz` | `project-a-test` | `project-b-test` |
| `cmdb_biz` | `project-a` | `project-b` |
| `cmdb_env` | `test` | `test` |
| OSS Bucket | `metrics-project-a-test` | `metrics-project-b-test` |
| Store Gateway | 1 | 1 |
| Compactor | 1 个活跃实例 | 1 个活跃实例 |

两个 Bucket 位于同一个 MinIO 实例中，但数据、Store Gateway、Compactor 和权限逻辑完全分开。

## 组件

Kind A：

- Prometheus + Thanos Sidecar + config-reloader。
- MinIO。
- Thanos Query。
- Store Gateway A、Store Gateway B。
- Compactor A、Compactor B。
- Grafana。
- Demo 应用。

Kind B：

- Prometheus + Thanos Sidecar + config-reloader。
- Demo 应用。

不部署 Federation、Query Frontend、多分片路由、生产级多副本或云托管监控组件。

## 数据流

```mermaid
flowchart TD
    PA[Kind A Prometheus + Sidecar] --> BA[(metrics-project-a-test)]
    PB[Kind B Prometheus + Sidecar] --> BB[(metrics-project-b-test)]
    BA --> SA[Store Gateway A]
    BB --> SB[Store Gateway B]
    PA --> Q[Thanos Query]
    PB --> Q
    SA --> Q
    SB --> Q
    Q --> G[Grafana]
    CA[Compactor A] --> BA
    CB[Compactor B] --> BB
```

近期查询同时访问两个 Sidecar，长期查询访问对应 Store Gateway。Query 按 `biz` 区分并聚合两个集群的数据。

## 网络

两个 Kind 集群不能直接使用对方的 Service DNS。跨集群访问使用 Kind 节点 IP 和 NodePort：

- Sidecar gRPC StoreAPI；
- MinIO S3 API；
- Thanos Query HTTP API；
- Grafana HTTP。

只在本地 Docker 网络开放这些测试端口，不向公网暴露。

## 配置与交付物

独立目录 `thanos-demo-deploy`，包含：

- 双集群 Kind 配置；
- Helmfile 和固定 Chart 制品；
- Prometheus、MinIO、Thanos、Grafana values；
- 初始化、验证和清理脚本；
- 部署与清理文档。

`.run/` 保存本地渲染结果和验证输出，不提交凭据、私钥或临时文件。

## 验收

1. 两个 Prometheus 均采集到本集群指标。
2. Query 的 Stores 中存在 Sidecar A/B 和 Store Gateway A/B。
3. `sum by (biz) (up)` 返回 `project-a-test` 和 `project-b-test` 两类结果。
4. Sidecar A 只写 Bucket A，Sidecar B 只写 Bucket B。
5. 近期指标与 Backfill 的长期指标均可查询。
6. 停止 Store Gateway A 后，Bucket B 查询仍正常。
7. 停止 Compactor A 后，查询继续，且无并发压缩写冲突。
8. 降采样和保留策略分别在两个分片生效。
9. 清理后两个 Kind 集群及本地测试凭据全部删除。

## 范围边界

本测试只验证最小功能闭环，不验证生产级高可用、多分片自动路由、OSS 云计费、Federation、Query Frontend 或跨地域网络。验证通过后，再按目标架构扩展副本、分片和持久化基础设施。
