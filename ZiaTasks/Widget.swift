import SwiftUI
import WidgetKit

struct TasksEntry: TimelineEntry {
  let date = Date()
  let count: Int?
}

struct TasksProvider: TimelineProvider {
  func placeholder(in context: Context) -> TasksEntry { TasksEntry(count: 3) }

  private func entry() -> TasksEntry {
    TasksEntry(
      count: UserDefaults(suiteName: "group.authcode.ZiaChat")?.object(forKey: "zia.taskCount")
        as? Int)
  }

  func getSnapshot(in context: Context, completion: @escaping (TasksEntry) -> Void) {
    completion(context.isPreview ? placeholder(in: context) : entry())
  }

  func getTimeline(in context: Context, completion: @escaping (Timeline<TasksEntry>) -> Void) {
    completion(Timeline(entries: [entry()], policy: .never))
  }
}

@main
struct ZiaTasks: Widget {
  var body: some WidgetConfiguration {
    StaticConfiguration(kind: "ZiaTasks", provider: TasksProvider()) { entry in
      VStack(alignment: .leading, spacing: 2) {
        HStack {
          Text("Zia").bold().italic()
          Spacer()
          Image(systemName: "checklist")
        }
        .foregroundStyle(Color(red: 1, green: 0.455, blue: 0))
        Spacer()
        Text(entry.count.map(String.init) ?? "—")
          .font(.system(size: 46, weight: .bold, design: .rounded))
          .minimumScaleFactor(0.55).lineLimit(1)
        Text(entry.count == nil ? "Abrir Zia" : entry.count == 1 ? "Pendiente" : "Pendientes")
          .font(.subheadline.weight(.medium))
      }
      .foregroundStyle(.white)
      .containerBackground(Color(white: 0.055), for: .widget)
    }
    .supportedFamilies([.systemSmall])
    .configurationDisplayName("Mis pendientes")
    .description("Consulta cuántas tareas tienes en Zia.")
  }
}
