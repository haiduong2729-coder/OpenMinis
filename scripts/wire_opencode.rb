require 'xcodeproj'

project_path = 'src/ios/Minis.xcodeproj'
project = Xcodeproj::Project.open(project_path)

target = project.targets.find { |t| t.product_type == 'com.apple.product-type.application' }
raise 'Không tìm thấy target ứng dụng iOS chính!' unless target

# 1. Gắn Local Swift Package: ../../Packages/OpenCodeCore (tính từ src/ios/)
pkg_rel_path = '../../Packages/OpenCodeCore'
pkg_ref = project.root_object.package_references.find do |ref|
  ref.isa == 'XCLocalSwiftPackageReference' && ref.relative_path == pkg_rel_path
end

unless pkg_ref
  pkg_ref = project.new(Xcodeproj::Project::Object::XCLocalSwiftPackageReference)
  pkg_ref.relative_path = pkg_rel_path
  project.root_object.package_references << pkg_ref
  puts "Đã thêm Local Package: #{pkg_rel_path}"
end

prod_dep = target.package_product_dependencies.find { |d| d.product_name == 'OpenCodeCore' }
unless prod_dep
  prod_dep = project.new(Xcodeproj::Project::Object::XCSwiftPackageProductDependency)
  prod_dep.package = pkg_ref
  prod_dep.product_name = 'OpenCodeCore'
  target.package_product_dependencies << prod_dep

  build_file = project.new(Xcodeproj::Project::Object::PBXBuildFile)
  build_file.product_ref = prod_dep
  target.frameworks_build_phase.files << build_file
  puts "Đã link OpenCodeCore vào target #{target.name}"
end

# 2. Thêm 5 file Swift mới (chỉ thêm nếu project chưa dùng synchronized folder)
uses_sync = File.read("#{project_path}/project.pbxproj").include?('PBXFileSystemSynchronizedRootGroup')
unless uses_sync
  swift_files = [
    'Agent/OpenCode/OpenCodeBridge.swift',
    'Views/Providers/OpenCodeProviderProfileView.swift',
    'Views/Chat/OpenCodeChatIntegration.swift',
    'Views/Chat/DiffViewerView.swift',
    'Views/Devices/ICTRLDevicesView.swift'
  ]

  group = project.main_group.find_subpath('OpenCodeIntegration', true)
  existing = target.source_build_phase.files.map { |f| f.file_ref&.real_path.to_s }

  swift_files.each do |rel|
    full = File.expand_path(File.join('src/ios', rel))
    next unless File.exist?(full)
    next if existing.include?(full)

    file_ref = group.new_reference(rel)
    target.add_file_references([file_ref])
    puts "Đã thêm file vào target: #{rel}"
  end
end

project.save
puts 'Cập nhật Minis.xcodeproj thành công!'
