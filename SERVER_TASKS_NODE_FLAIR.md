# 服务端待办 —— `/thread` 回复缺少节点用户标识(author_flair)

iOS 客户端的楼中楼(嵌套)视图读的是 `GET /api/v1/topics/{id}/thread`,而这个接口返回的帖子**没有 `author_flair`**,所以回复者名字旁的节点徽章(节点用户标识)不显示。平铺视图用的 `GET /api/v1/topics/{id}` 是有的。

## 现状

以主题 120563 为例(2026-12-03):

| 楼层 | 作者 | `/topics/120563` | `/topics/120563/thread` |
|---|---|---|---|
| #2 | jasons | 创始人 | 无 |
| #4 | coujidan | 星海漫游 | 无 |
| #6 | tans | 猎光者 | 无 |
| #7 | James | 桃源客 | 无 |
| #9 | Luis_L | 拾光人 | 无 |

## 需要

`GET /api/v1/topics/{id}/thread`(包括带 `parent=` 的子回复分页)返回的每个帖子,**按 `/topics/{id}` 完全相同的方式**带上 `author_flair`:

```json
"author_flair": { "id": 3, "text": "星海漫游", "color": "#…", "style": "…", "icon": "…" }
```

- 字段形状与 `/topics/{id}` 一致;
- 作者在该节点没有标识时**省略这个键**(与 `/topics/{id}` 一致)。

## 客户端临时方案

客户端打开嵌套视图第一页时,会额外请求 `/topics/{id}?limit=50`,把这 50 帖里出现过的作者徽章按用户名套用到 `/thread` 的回复上。**只覆盖在前 50 帖里发过言的作者**,长帖后面才出现的人依然没有徽章。服务端补上后这个额外请求可以去掉。
