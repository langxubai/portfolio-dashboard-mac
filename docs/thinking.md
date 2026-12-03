This is the thinking process for the Finance Board Mac application for human beings who designed and implemented it. It documents the reasoning, design decisions, and implementation details for the project.

1. 目前没有增加资产的功能，或者不需要像docker版本一样，能不能按照名字或者代码直接联网搜索资产信息。
2. 数据库（所有的表格）需要同时保留本地和supabase两种连接方式，以及直接导入从supabase下载的csv文件的能力。我的考虑是，对于大多数个人使用可能直接放在本地比较好，如果需要在多台设备之间同步，则可以通过supabase连接。
3. 删除交易记录功能。
4. 价格提醒没有接入supabase上的alert表格。
5. 用户应能够方便地查看提醒规则的触发历史和状态，例如显示最近触发时间、触发条件和结果，确保用户能够及时了解重要信息。
6. 优化UI
   - 优化字体、居中布局等问题，提升界面美观性和可读性。
   - 主窗口布局需要更加直观，原来docker里面的各资产占比的圆形图、各资产未实现收益柱状表格都应该放进来。
   - 图表和数据的展示应支持缩放、筛选和排序，提升用户交互体验。
   - 表单输入应自动验证，减少用户操作错误。
   - 用户操作应提供明确的反馈，例如保存成功、删除成功或错误提示，提升用户信任感。
   - 用户应能够方便地自定义界面元素，例如调整布局、字体大小和颜色，提升个性化体验。
   - 界面应提供数据导出功能，例如将数据导出为 CSV 或 JSON，提升数据灵活性和可移植性。
   - 用户应能够方便地管理自己的偏好设置，例如调整界面语言、主题和通知设置，提升个性化体验。