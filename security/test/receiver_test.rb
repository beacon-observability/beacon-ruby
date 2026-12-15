# frozen_string_literal: true

require 'test_helper'
require 'semantic_receiver'

class ReceiverTest < Minitest::Test
  INVENTORY_FIELDS = %w[instance_id collection_id snapshot_hash event_ids].freeze
  ROOT = File.join(__dir__, 'fixtures/test-vectors/security-wire-v1')

  def test_all_receiver_scenarios_from_independent_initial_state
    scenarios = JSON.parse(File.read(File.join(ROOT, 'receiver-scenarios.json')))['scenarios']
    assert_equal 10, scenarios.size
    scenarios.each do |scenario|
      receiver = SemanticReceiver.new
      scenario['steps'].each do |step|
        type = step['request'].start_with?('finding') ? SemanticReceiver::Proto::ExportFindingsRequest : SemanticReceiver::Proto::PublishSbomRequest
        request = type.decode(File.binread(File.join(ROOT, step['request'], 'request.bin')))
        response = receiver.receive(request)
        actual_rejected = response.partial_success&.rejected&.map(&:event_id) || []
        expected = step['expect']
        assert_equal expected['rejected_event_ids'], actual_rejected, scenario['name']
        assert_equal expected['finding_event_ids'].sort, receiver.findings.keys.sort, scenario['name']
        if expected['inventory'].nil?
          assert_nil receiver.inventory, scenario['name']
        else
          inventory = receiver.inventory
          INVENTORY_FIELDS.each { |key| assert_equal expected['inventory'][key], inventory[key.to_sym], scenario['name'] }
          assert_equal normalize(expected['inventory']['dependencies']), normalize(inventory[:dependencies].map { |dep| dep.to_h.transform_keys(&:to_s) }), scenario['name']
        end
      end
    end
  end

  private

  def normalize(dependencies)
    dependencies.map { |dep| dep.merge('version' => dep.fetch('version', '')) }.sort_by { |dep| JSON.generate(dep.sort.to_h) }
  end
end
