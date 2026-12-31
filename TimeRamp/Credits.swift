import SwiftUI

struct CreditsView: View {
    private let items = [
        ("see-through (layer naming and order)", "Apache-2.0", "https://github.com/shitagaki-lab/see-through"),
        ("rife-ncnn-vulkan © nihui", "MIT", "https://github.com/nihui/rife-ncnn-vulkan"),
        ("Practical-RIFE © hzwer", "MIT", "https://github.com/hzwer/Practical-RIFE"),
        ("SAM 2.1 © Meta", "Apache-2.0", "https://github.com/facebookresearch/sam2"),
        ("LaMa", "Apache-2.0", "https://github.com/advimman/lama"),
        ("BiRefNet (not yet bundled)", "MIT", "https://github.com/ZhengPeng7/BiRefNet"),
        ("Real-ESRGAN", "BSD-3-Clause", "https://github.com/xinntao/Real-ESRGAN"),
        ("ncnn © Tencent", "BSD-3-Clause", "https://github.com/Tencent/ncnn")
    ]
    var body: some View {
        List {
            Section("Credits to Camie") {
                ForEach(items, id: \.2) { item in
                    Link(destination: URL(string: item.2)!) {
                        VStack(alignment: .leading) { Text(item.0); Text(item.1).font(.caption).foregroundColor(.gray) }
                    }
                }
            }
            Text("Full license texts are at each link. The anime parts parser's weights state no explicit redistribution license.").font(.footnote)
        }
    }
}
