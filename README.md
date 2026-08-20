### 1.更新和启动

#### 🚀 启动

```powershell
dsh web                          # CLI 启动
# 或
npx @deepseek-ai/dsh web
```

桌面版:双击桌面 `DeepSeek` 图标(若 CLI 已占 3080,自动复用 CLI)

#### 🔄 更新

```powershell
npm install -g @deepseek-ai/dsh@latest   # 升 CLI 到最新稳定版
# 预览版才用:
npm install -g @deepseek-ai/dsh@next
```

**桌面应用不能单独更新内核**,等作者发新版重装(注意防篡改,别手动换包)。

桌面版：

**GitHub 仓库**:https://github.com/XinXie-Condex/DeepSeek-Harness-Desktop

**Releases 发布页(看新版/下载)**: https://github.com/XinXie-Condex/DeepSeek-Harness-Desktop/releases

#### 🔍 查版本

```powershell
dsh --version
npm view @deepseek-ai/dsh version
npm view @deepseek-ai/dsh dist-tags
```





### 2.插件位置和配置文件位置

#### 你的"web profile"里已经装了完整插件树

```
C:\Users\hurri\.dsh\profiles\node_modules\
  ├── @deepseek-ai\dsh-web-app          ← 插件入口(bundle)
  ├── @deepseek-ai\dsh-client-ui-*      ← 所有 UI 插件
  ├── openai / @google\genai / express  ← 第三方依赖
  └── ...(几百个包,和你桌面版内置的几乎一模一样)
```

**关键点:这套插件树装在 `~/.dsh/profiles/` 下,而不是任何一方的安装目录里。**

#### 配置也是共用的

```
C:\Users\hurri\.dsh\profiles\web\
  ├── package.json        ← 声明 bundles: dsh-base + dsh-web-app
  ├── cordis.yml          ← 插件加载配置
  └── cordis.patch.yml    ← 你的个性化插件配置
```





### 3.npm使用镜像（此处手动更新桌面版dsh）

--registry=https://registry.npmmirror.com

- `--no-save`:不写 package.json,保持 bundle 结构干净
- `--registry=...`:强制走国内镜像,避免连 npmjs.org 卡死
- 缓存写 C 盘是 npm 固有行为,无法完全避免,但**不影响 D 盘的最终安装结果**,只是 C 盘多占点缓存空间(可以之后 `npm cache clean` 清掉)

```bash
# 1. 备份旧 bundle(防止翻车,可回滚)
Copy-Item D:\DeepSeek\runtime\bundle D:\DeepSeek\runtime\bundle.bak -Recurse

# 2. 在 bundle 目录里更新 dsh 到最新稳定版(装到 D 盘本地 node_modules)
cd D:\DeepSeek\runtime\bundle
npm install @deepseek-ai/dsh@latest --no-save --registry=https://registry.npmmirror.com

# 3. 验证
node -e "console.log(require('./node_modules/@deepseek-ai/dsh/package.json').version)"
```





### 4.pnpm和npm下载位置

**不共用下载的组件**

`pnpm` 和 `npm` 在如何存储下载的依赖包上，采用了完全不同的机制。

- **`npm` 的存储方式**：`npm` 将每个项目的依赖包存放在该项目自己的 `node_modules` 文件夹里。虽然也有一个全局缓存目录（通常在 `~/.npm`），但这个缓存主要是为了加速下载，不同项目的实际依赖文件是相互独立的，因此比较占用磁盘空间。
- **`pnpm` 的存储方式**：`pnpm` 的设计更为高效。它会将所有依赖包统一存放在一个全局的内容寻址存储（content-addressable store）中，默认路径通常在 `~/.pnpm-store/` 下。然后，通过**硬链接（hard links）** 和**符号链接（symlinks）** 的方式，让各个项目去引用这个全局仓库里的文件。这种设计极大地节省了磁盘空间，并提高了安装速度。

由于存储机制完全不同，`pnpm` 和 `npm` 的依赖包存储位置是分开的，自然不会共用。



### 5.pnpm和npm镜像源复用

| 配置         | 值                                                       |
| ------------ | -------------------------------------------------------- |
| npm registry | `https://registry.npmmirror.com`(国内镜像)               |
| `~/.npmrc`   | `registry=https://registry.npmmirror.com` ← **关键在这** |
| `~/.pnpmrc`  | 不存在(无需配置)                                         |
| pnpm         | 已可用(`C:\nvm4w\nodejs\pnpm.ps1`)                       |

**pnpm 默认会读取 `~/.npmrc` 里的 `registry` 配置。** 你已经在 `~/.npmrc` 里写好了国内镜像,所以 pnpm 会**自动继承同一个镜像源**——不需要像 npm 那样专门给 pnpm 配一次。

想让 **pnpm 用和 npm 不同的源**时(比如 npm 走官方、pnpm 走镜像),才需要建 `~/.pnpmrc` 单独写

**下载中改变（只对当前下载有效）：**

```ini
# ~/.pnpmrc(一般不需要)(在下载的时候加在后面)
registry=https://registry.npmmirror.com
```

**直接只修改配置：**

```bash
pnpm config set registry https://registry.npmmirror.com
#直接打开对应文件也是可以修改的
```



### 6.余额插件（需要开启pnpm）

**dsh-quota**

```bash
dsh plugin --profile web add dsh-quota
```

插件通过**官方 API 直查**支持的平台,共 **16 个**(配置对应环境变量 key 即自动出现):

| 平台                       | 需要的环境变量                                   | 查询接口                                       |
| -------------------------- | ------------------------------------------------ | ---------------------------------------------- |
| **DeepSeek**               | `DEEPSEEK_API_KEY`                               | api.deepseek.com/user/balance ✅ 你已有         |
| **Kimi Code**              | `KIMI_CODING_API_KEY` / `KIMI_API_KEY`           | api.kimi.com/coding/v1/usages                  |
| **智谱 Coding Plan**       | `ZAI_CODING_CN_API_KEY` 等 4 个                  | open.bigmodel.cn/api/monitor/usage/quota/limit |
| **Z.AI Coding**            | `ZAI_API_KEY`                                    | api.z.ai/api/monitor/usage/quota/limit         |
| **Moonshot**               | `MOONSHOT_API_KEY`                               | api.moonshot.cn/v1/users/me/balance            |
| **OpenRouter**             | `OPENROUTER_API_KEY`                             | openrouter.ai/api/v1/credits                   |
| **SiliconFlow(国际/国内)** | `SILICONFLOW_API_KEY` / `SILICONFLOW_CN_API_KEY` | /v1/user/info                                  |
| **MiniMax(国际/国内)**     | `MINIMAX_API_KEY` / `MINIMAX_CN_API_KEY`         | /v1/token_plan/remains                         |
| **StepFun**                | `STEP_API_KEY` / `STEPFUN_API_KEY`               | api.stepfun.com/v1/accounts                    |
| **Grok / xAI**             | `XAI_API_KEY`                                    | api.x.ai/v1/billing/credits                    |
| **OpenCode Go**            | `OPENCODE_GO_API_KEY`                            | opencode.ai/zen/go/v1/usage                    |
| **DeepInfra**              | `DEEPINFRA_API_KEY` / `DEEPINFRA_TOKEN`          | /payment/checklist                             |
| **Venice**                 | `VENICE_API_KEY` / `VENICE_KEY`                  | /api/v1/billing/balance                        |
| **NeuralWatt**             | `NEURALWATT_API_KEY`                             | /v1/quota                                      |

规则：

- **"固定"平台**(始终显示):Kimi Code、DeepSeek、智谱 Coding Plan——即使没 key 也显示"未配 Key"
- **"自动发现"平台**(其余 13 个):**没配 key 就完全隐藏**,配了才出现
- **MCP 平台**(5 个):智谱 BigModel、通义千问、超算、TokenRouter、SupaWriter——需要额外注册 MCP 服务器,你目前没注册所以显示"失败"

**没有 OpenAI(GPT)和，Gemini，Claude Code**,因为它们官方不提供余额查询接口
