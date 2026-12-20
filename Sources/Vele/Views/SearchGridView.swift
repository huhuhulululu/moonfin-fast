import SwiftUI
import VeleCore

struct SearchGridView: View {
    let title: String
    let items: [VeleItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 20, weight: .bold))
                .padding(.horizontal, 24)
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 176, maximum: 176), spacing: 14, alignment: .top)],
                alignment: .leading,
                spacing: 18
            ) {
                ForEach(items) { item in
                    MediaCard(item: item)
                }
            }
            .padding(.horizontal, 24)
        }
    }
}
