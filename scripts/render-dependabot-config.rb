#!/usr/bin/env ruby
# Exits 3 when the existing config holds something the template cannot carry
# over, so a person has to look at it.

require "yaml"

template_path, existing_path, ecosystems = ARGV
used = ecosystems.to_s.split(",") + ["github-actions"]
templated = ["composer", "npm", "github-actions"]

def manual(reason)
  warn reason
  exit 3
end

def default_major_ignore?(entry)
  entry["dependency-name"] == "*" &&
    entry.keys.sort == ["dependency-name", "update-types"] &&
    entry["update-types"] == ["version-update:semver-major"]
end

def render_entry(entry)
  entry.each_with_index.map do |(key, value), index|
    prefix = index.zero? ? "      - " : "        "
    next "#{prefix}#{key}: #{value.to_s.inspect}\n" unless value.is_a?(Array)

    "#{prefix}#{key}:\n" + value.map { |item| "          - #{item.to_s.inspect}\n" }.join
  end.join
end

existing = File.exist?(existing_path.to_s) ? (YAML.safe_load(File.read(existing_path)) || {}) : {}
manual("has registries") if existing["registries"]

updates = existing["updates"] || []
updates.each do |update|
  next if templated.include?(update["package-ecosystem"]) && [nil, "/"].include?(update["directory"])

  manual("has updates for #{update["package-ecosystem"]} in #{update["directory"] || update["directories"]}")
end

header, *blocks = File.read(template_path).split(/^(?=  - package-ecosystem:)/)

rendered = blocks.filter_map do |block|
  ecosystem = block[/package-ecosystem: "([^"]+)"/, 1]
  next unless used.include?(ecosystem)

  own = updates.find { |update| update["package-ecosystem"] == ecosystem }
  extra = (own&.dig("ignore") || []).reject { |entry| default_major_ignore?(entry) }
  next block if extra.empty?

  lines = extra.map { |entry| render_entry(entry) }.join
  lines = "    ignore:\n#{lines}" unless block.include?("    ignore:\n")
  block.sub("    schedule:\n", "#{lines}    schedule:\n")
end

output = header + rendered.join
output = output.rstrip + "\n"
YAML.safe_load(output)
print output
