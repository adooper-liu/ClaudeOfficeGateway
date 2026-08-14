# 网关 Skill 放置目录

把带 YAML frontmatter 的 `.md` 放在本目录即可，injector 按修改时间热加载，不必重启服务。

完整说明、适用场景、触发词写法见：[`docs/gateway-skills.md`](../docs/gateway-skills.md)

要点：只放插件技能目录里加不进去的内部规范（选品 SOP、报表口径、输出模板）。不要重复插件已有的 `product-info-search`，也不要把 `web_fetch` / `get_weather` 的用法写成 skill。
