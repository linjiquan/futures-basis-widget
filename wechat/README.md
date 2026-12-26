# 期货贴水看板 · 微信小程序

在微信开发者工具里导入本目录 `wechat/`，填入自己的小程序 AppID。`project.config.json` 中的 `touristappid` 是导入占位值。前端使用原生小程序组件，无需构建 npm 包。 [微信开发者工具](https://developers.weixin.qq.com/miniprogram/dev/devtools/download.html)

小程序沿用 Android 版的浅灰界面、蓝色分组和六列表格。默认显示 IC、IM 和铁矿石，支持选择标的、恢复默认、点击刷新、点按查看行情详情、收盘补数和缓存恢复。打开页面时轮询，切到后台时暂停。悬浮窗、托盘和系统桌面小组件属于 Windows 或 Android 的交互，小程序内使用前台看板和点按详情。

## 行情接入

### HTTPS 直连

`miniprogram/config.js` 的 `cloudEnv` 默认留空。直连模式用腾讯指数行情、东方财富期货与期权行情，以及能通过 HTTPS 访问的中金所文件。请在微信公众平台的开发设置中配置所使用的 **request 合法域名**。真机和发布版按微信的域名与 HTTPS 规则请求。 [腾讯网络文档](https://indonesia.tencentcloud.com/zh/document/product/1219/61745)

| 用途 | 域名 |
| --- | --- |
| 腾讯指数即时价 | `https://qt.gtimg.cn` |
| 腾讯指数分时和日线 | `https://web.ifzq.gtimg.cn` |
| 东方财富中金所和大商所报价 | `https://futsseapi.eastmoney.com` |
| 东方财富期权链（ETF 期权、股指期权） | `https://push2.eastmoney.com` |
| 新浪期货和指数报价 | `https://hq.sinajs.cn` |
| 中金所挂牌参数及日行情 | `https://www.cffex.com.cn` |
| 节假日文件及备份 | `https://fastly.jsdelivr.net`、`https://cdn.jsdelivr.net`、`https://gcore.jsdelivr.net`、`https://raw.githubusercontent.com` |

新浪在部分环境要求请求端提供符合预期的 Referer。微信直连失败时会继续使用备源。中金所挂牌参数取不到时，按合约月份和交易日历推算。取不到可配对的新报价时，界面会显示报价状态，并注明缓存的来源及时间。

### 可选行情云函数

如果直连访问受限，或需要采用与桌面版一致的新浪优先路径，可以在已绑定该 AppID 的微信云开发环境中部署 `cloudfunctions/quotes`。选择 Node.js 18 或更新的可用运行时，并将函数执行超时设为至少 5 秒。然后在 `miniprogram/config.js` 填入 `cloudEnv`。云函数校验请求参数，使用对应来源的 Referer，并解码 GB18030 数据。它沿用桌面版的中金所 HTTP 源地址，微信端通过云开发 API 访问。云调用失败时客户端仍会尝试直连。 [微信云开发接入说明](https://docs.cloudbase.net/recipes/add-cloud-function-wechat-miniprogram)

## 计算口径

- 股指以对应现货指数减具体期货合约价格，按交割日和报价日期之间的自然日作简单年化。临到期时可能出现较大的年化值，判断时可同时查看贴水点数。
- 铁矿石和豆粕以未来 1、5、9 月合约中的第一个作为近月。远月的贴水以近月减远月计算，年化使用两个合约的个人持仓截止日之差。
- 缓存保留最后一次有效的盘口配对和收盘快照，显示时带有行情来源、时间和当前状态。

## 本地验证

在仓库根目录运行 `node --test wechat/tests/*.test.js`。测试使用固定报价和时钟覆盖行情配对、计算和缓存等逻辑，无需微信账号或外网。
