# MatWeb 材料性能查询与证据追溯

数据库原理课程项目。Vue 3 和 Flask 独立运行，三个 JSON 接口分别提供材料目录、性能详情、固定版本证据。数据库使用 PostgreSQL。浏览器不需要数据库凭据。

## 运行课程演示

Windows 安装 Node.js 24、Python 3.11 或更新版本。本机 WSL 发行版为 Ubuntu-22.04，安装 PostgreSQL 18、Python 3 和 uv。前端依赖由 npm 锁文件固定。

在仓库根目录的 PowerShell 运行以下命令。

```powershell
npm --prefix frontend ci
python launch.py sample
```

打开 http://127.0.0.1:5186/ 。首次从源码启动时，脚本在 WSL 用户目录下建立独立实例，用 SQL 公式现场生成 12 个虚构材料，每个材料有两条性能记录。数据库只监听专用 Unix 套接字。演示不需要远端账号。用 Ctrl+C 停止前后端。也可以分两个终端执行 `wsl -d Ubuntu-22.04 -e bash serve.sh` 与 `npm --prefix frontend run dev`。

1. 搜索样本号 `000001`，查看两条不同条件的演示强度记录。
2. 在板厚栏输入 `10`，点击“应用”。服务器筛选后仅剩第 2 行。
3. 点击“第 2 行”回查原表字段和版本。另开终端执行 `python checks/contract.py` 测试干净检出的生成库。
4. 执行 `npm --prefix frontend run build` 构建静态前端。生产托管时将 /api/ 反向代理到 Flask。

## 架构与接口

```text
Vue 3 / Vite → HTTP JSON → Waitress / Flask → PostgreSQL
                               ├─ 本地练习库，psycopg
                               └─ 可选全量库，pg8000 经 SSH 只读访问
```

| 请求 | 行为 |
|---|---|
| GET /api/materials?q=...&limit=10&offset=0 | 按名称、牌号或样本号定位，保留前导零，返回总数和下一页位置 |
| GET /api/materials/{id}?thickness_mm=10 | 先按厚度条件筛选，再分页。省略厚度时也展示未声明厚度的记录。limit 取 1 至 100。 |
| GET /api/observations/{id}?version=0&catalog=1 | 使用列表给出的记录版本与词典版本查询证据。版本参数必须成对出现。 |

性能关键词和分类在当前页筛选。板厚由 PostgreSQL 的 match_thickness 判定，范围采用闭区间，典型值不会因缺少厚度而被默认纳入。原网站模板及审阅实现留在后端，课程查询端只使用 JSON。远端模式只允许上述三个 GET 接口。

## 可选的全量只读模式

需要已授权的跳板机、数据库主机 SSH 别名、两端已校验的主机密钥、远端 nc 和只读角色。将个人设置保存在未跟踪的 live.local.toml 文件中。字段 jump、destination、socket、database、role 分别表示跳板机别名、第二跳别名、远端 PostgreSQL Unix 套接字绝对路径、数据库名、只读角色。无需将密码或密钥写入项目。

```powershell
python -m venv .venv
.\.venv\Scripts\python -m pip install -r backend/requirements-live.txt
python launch.py live
```

访问 http://127.0.0.1:5187/ 。每次请求在独立只读事务内运行，结束后关闭 SSH 通道。连接失败返回错误，不切换数据源。前端只向同源 /api/ 发送请求。远端模式不会执行初始化或迁移脚本。

## 文件索引

- frontend/App.vue 管理材料列表、性能条件和证据弹窗。
- backend/matweb_fetcher/material_review/web.py 定义路由，store.py 复用查询与数值格式化。
- backend/live.py 限制请求方法与路由，live_db.py 负责双跳传输与只读权限检查。
- database/schema.sql 定义八张核心表。backend 下的 SQL 定义版本、字典与查询函数。
- database/exercise.sql 仅生成虚构练习记录。仓库不包含真实样本、内部配置、原站快照、原始 HTML 或访问凭据。
