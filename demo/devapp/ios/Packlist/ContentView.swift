import SwiftUI

struct Item: Identifiable {
    let id = UUID()
    let name: String
    var done = false
}

struct ContentView: View {
    @State private var items = [
        Item(name: "Tent"), Item(name: "Sleeping bag"), Item(name: "Headlamp"),
        Item(name: "Water filter"), Item(name: "Stove"),
    ]

    var packed: Int { items.filter { $0.isDone }.count }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach($items) { $item in
                        Button {
                            item.done.toggle()
                        } label: {
                            HStack {
                                Image(systemName: item.done ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(item.done ? .green : .secondary)
                                    .font(.title2)
                                Text(item.name).foregroundStyle(.primary)
                            }
                        }
                        .accessibilityLabel(item.name)
                    }
                } footer: {
                    Text("\(packed) of \(items.count) packed").font(.headline)
                }
            }
            .navigationTitle("Packlist")
        }
    }
}
