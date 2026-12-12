# ==================
# Main file for ScaleBy extension
# by Alex Schreyer
# ==================


require 'sketchup.rb'
require 'json'
require 'base64'


# ==================


module AS_Extensions

  module AS_ScaleBy
  
  
    # ==================
    
    
    # Helper function to convert a SketchUp color to greyscale (0..1)
    def self.grey( color )
      g = color.red.to_f / 255 * 0.2126 + 
          color.green.to_f / 255 * 0.7152 + 
          color.blue.to_f / 255 * 0.0722
      return g
    end  
    
    
    # ==================
    
    
    # Helper function to clamp a float to [0.0, 1.0] (Ruby 2.2 compatible)
    def self.clamp01( val )
      v = val.to_f
      v = 0.0 if v < 0.0
      v = 1.0 if v > 1.0
      return v
    end


    # Helper to load an ImageRep safely
    def self.load_image_rep( path )
      ir = Sketchup::ImageRep.new
      ir.load_file( path )
      if ir.width <= 0 || ir.height <= 0
        raise "Image dimensions are invalid (#{ir.width}x#{ir.height})."
      end
      return ir
    end


    # Build thumbnail payload for the HtmlDialog (data URL or sampled RGBA bytes)
    def self.image_preview_payload( path, ir )
      ext = File.extname( path ).downcase
      payload = {
        :name => File.basename( path ),
        :path => path,
        :width => ir.width,
        :height => ir.height
      }

      if [ '.jpg', '.jpeg', '.png', '.bmp' ].include?( ext ) && File.size( path ) <= 2_000_000
        mime = case ext
               when '.png' then 'image/png'
               when '.bmp' then 'image/bmp'
               else 'image/jpeg'
               end
        payload[:data_url] = "data:#{mime};base64,#{Base64.strict_encode64( File.binread( path ) )}"
      else
        max_dim = 96.0
        scale = [ max_dim / [ ir.width, ir.height ].max, 1.0 ].min
        tw = [ ( ir.width * scale ).round, 1 ].max
        th = [ ( ir.height * scale ).round, 1 ].max
        bytes = "".b
        th.times do |row|
          v = th > 1 ? 1.0 - ( row.to_f / ( th - 1 ) ) : 0.5
          tw.times do |col|
            u = tw > 1 ? col.to_f / ( tw - 1 ) : 0.5
            c = ir.color_at_uv( u, v, true )
            bytes << c.red << c.green << c.blue << 255
          end
        end
        payload[:thumb_w] = tw
        payload[:thumb_h] = th
        payload[:rgba_b64] = Base64.strict_encode64( bytes )
      end

      return payload
    end


    # Determine model length unit suffix and suggested motion slider range
    def self.model_unit_info( mod, bb_max_dim )
      unit_idx = mod.options['UnitsOptions']['LengthUnit'] rescue 0
      # 0=in, 1=ft, 2=mm, 3=cm, 4=m, 5=yd
      factor, suffix = case unit_idx
                       when 1 then [ 12.0, "'" ]
                       when 2 then [ 1.0 / 25.4, "mm" ]
                       when 3 then [ 1.0 / 2.54, "cm" ]
                       when 4 then [ 1.0 / 0.0254, "m" ]
                       when 5 then [ 36.0, "yd" ]
                       else        [ 1.0, "" ]
                       end
      dim_inches = bb_max_dim.to_f > 1.0e-4 ? bb_max_dim.to_f : 120.0
      max_disp = ( dim_inches / factor ).round( 2 )
      max_disp = 10.0 if max_disp <= 0.0
      return { :unit_suffix => suffix, :max_motion => max_disp }
    end


    MIN_SCALE_FACTOR = 0.001

    # Ensure a scaling factor is finite and never zero or near-zero
    def self.safe_scale_factor( factor )
      return MIN_SCALE_FACTOR if factor.nil? || !factor.respond_to?( :to_f )
      f = factor.to_f
      return MIN_SCALE_FACTOR if f.nan? || f.infinite?
      if f.abs < MIN_SCALE_FACTOR
        return f < 0.0 ? -MIN_SCALE_FACTOR : MIN_SCALE_FACTOR
      end
      return f
    end


    # Build transformation from type string and computed factor
    def self.build_object_transform( transform_type, factor )
      case transform_type
      when "Scaling in RED"
        Geom::Transformation.scaling( self.safe_scale_factor( factor ), 1, 1 )
      when "Scaling in GREEN"
        Geom::Transformation.scaling( 1, self.safe_scale_factor( factor ), 1 )
      when "Scaling in BLUE"
        Geom::Transformation.scaling( 1, 1, self.safe_scale_factor( factor ) )
      when "Rotation about RED"
        Geom::Transformation.rotation( [ 0, 0, 0 ], [ 1, 0, 0 ], factor.to_f.degrees )
      when "Rotation about GREEN"
        Geom::Transformation.rotation( [ 0, 0, 0 ], [ 0, 1, 0 ], factor.to_f.degrees )
      when "Rotation about BLUE"
        Geom::Transformation.rotation( [ 0, 0, 0 ], [ 0, 0, 1 ], factor.to_f.degrees )
      when "Motion in RED"
        Geom::Transformation.translation( [ factor.to_f, 0, 0 ] )
      when "Motion in GREEN"
        Geom::Transformation.translation( [ 0, factor.to_f, 0 ] )
      when "Motion in BLUE"
        Geom::Transformation.translation( [ 0, 0, factor.to_f ] )
      else
        Geom::Transformation.scaling( self.safe_scale_factor( factor ) )
      end
    end


    # Observer that tracks external model edits/undos while a live preview dialog is open
    class ImagePreviewModelObserver < Sketchup::ModelObserver
      def initialize( state )
        @state = state
      end

      def onTransactionCommit( _model )
        return if @state[:internal_op]
        @state[:can_undo_preview] = false
      end

      def onTransactionUndo( _model )
        return if @state[:internal_op]
        @state[:applied_once] = false
        @state[:can_undo_preview] = false
      end

      def onTransactionRedo( _model )
        return if @state[:internal_op]
        @state[:can_undo_preview] = false
      end
    end


    # Observer that tracks attractor moves, removals, and undo/redo
    class AttractorEntitiesObserver < Sketchup::EntitiesObserver
      def initialize( state )
        @state = state
      end

      def onElementModified( _entities, entity )
        return if @state[:internal_op]
        if @state[:attractor_lookup][entity]
          AS_ScaleBy.schedule_attractor_refresh( @state )
        end
      end

      def onElementRemoved( _entities, _entity_id )
        return if @state[:internal_op]
        AS_ScaleBy.schedule_attractor_refresh( @state )
      end
    end


    class AttractorModelObserver < Sketchup::ModelObserver
      def initialize( state )
        @state = state
      end

      def onTransactionUndo( _model )
        return if @state[:internal_op]
        AS_ScaleBy.schedule_attractor_refresh( @state )
      end

      def onTransactionRedo( _model )
        return if @state[:internal_op]
        AS_ScaleBy.schedule_attractor_refresh( @state )
      end
    end


    # Compute bounding box dimensions for a collection of entities
    def self.compute_bounds_info( entities )
      bb = Geom::BoundingBox.new
      entities.each { |e| bb.add( e.bounds ) }
      bb_min = bb.min
      bb_dim = bb.max - bb_min
      x_dim = bb_dim.x.to_f
      y_dim = bb_dim.y.to_f
      z_dim = bb_dim.z.to_f
      return {
        :bb_min => bb_min,
        :x_dim => x_dim,
        :y_dim => y_dim,
        :z_dim => z_dim,
        :max_dim => [ x_dim.abs, y_dim.abs, z_dim.abs ].max
      }
    end


    # Normalize a 3D point into [0..1] bounding box UV coordinates
    def self.normalize_point( pt, bounds_info )
      bb_min = bounds_info[:bb_min]
      x_dim = bounds_info[:x_dim]
      y_dim = bounds_info[:y_dim]
      z_dim = bounds_info[:z_dim]
      return {
        :nx => x_dim.abs > 1.0e-6 ? self.clamp01( ( pt.x - bb_min.x ).to_f / x_dim ) : 0.0,
        :ny => y_dim.abs > 1.0e-6 ? self.clamp01( ( pt.y - bb_min.y ).to_f / y_dim ) : 0.0,
        :nz => z_dim.abs > 1.0e-6 ? self.clamp01( ( pt.z - bb_min.z ).to_f / z_dim ) : 0.0
      }
    end


    # Compute and cache sampled grayscale values for the current image and orientation
    def self.cached_grey_values( state, orientation )
      cache_key = [ state[:image_path], orientation ]
      if state[:grey_cache_key] != cache_key
        ir = state[:ir]
        state[:grey_values] = state[:items].map do |st|
          u, v = case orientation
                 when "RED-BLUE (x-z)"   then [ st[:nx], st[:nz] ]
                 when "GREEN-BLUE (y-z)" then [ st[:ny], st[:nz] ]
                 else                         [ st[:nx], st[:ny] ]
                 end
          self.grey( ir.color_at_uv( u, v, true ) )
        end
        state[:grey_cache_key] = cache_key
      end
      return state[:grey_values]
    end


    # Undo the previous geometry preview step safely before applying a new one or cancelling
    def self.undo_preview_if_needed( state )
      return unless state[:applied_once] && state[:can_undo_preview]

      state[:internal_op] = true
      begin
        Sketchup.undo
      ensure
        state[:internal_op] = false
        state[:applied_once] = false
      end
    end


    TRANSFORMATION_TYPES = [
      "Uniform Scaling",
      "Scaling in RED",
      "Scaling in GREEN",
      "Scaling in BLUE",
      "Rotation about RED",
      "Rotation about GREEN",
      "Rotation about BLUE",
      "Motion in RED",
      "Motion in GREEN",
      "Motion in BLUE"
    ].freeze


    # Collect selected groups/components with normalized coordinates inside their combined bounds
    def self.collect_object_states( sel, excluded_entities = [] )
      all_objects = []
      all_objects.push( *sel.grep( Sketchup::ComponentInstance ) )
      all_objects.push( *sel.grep( Sketchup::Group ) )
      all_objects -= excluded_entities unless excluded_entities.empty?
      return nil if all_objects.empty?

      bounds_info = self.compute_bounds_info( all_objects )
      object_states = all_objects.map do |e|
        cen = e.is_a?( Sketchup::ComponentInstance ) ? e.transformation.origin : e.bounds.center
        coords = self.normalize_point( cen, bounds_info )
        {
          :entity => e,
          :orig_t => e.transformation,
          :orig_cen => cen,
          :nx => coords[:nx],
          :ny => coords[:ny],
          :nz => coords[:nz]
        }
      end

      return { :items => object_states, :bounds_info => bounds_info }
    end


    # Apply precomputed per-object factors from original transforms in a single coalesced undo step
    def self.apply_object_scales( state, transform_type, factors, saved_params, force_transparent = false )
      is_scaling = transform_type.include?( "Scaling" ) || !TRANSFORMATION_TYPES.include?( transform_type )
      mod = state[:model]
      transparent = force_transparent || state[:applied_once]
      state[:internal_op] = true
      mod.start_operation( state[:toolname], true, false, transparent )

      begin
        state[:items].each_with_index do |st, idx|
          e = st[:entity]
          next unless e.valid?

          factor = factors[idx]
          if is_scaling
            factor = self.safe_scale_factor( factor )
          else
            f = factor.respond_to?( :to_f ) ? factor.to_f : 0.0
            factor = ( f.nan? || f.infinite? ) ? 0.0 : f
          end

          t = self.build_object_transform( transform_type, factor )
          e.transformation = st[:orig_t] * t
        end

        mod.commit_operation
        state[:applied_once] = true
        state[:current_params] = saved_params
        Sketchup.status_text = "#{state[:toolname]} | Updated #{state[:items].length} objects"
        return { :ok => true }
      rescue Exception => ex
        mod.abort_operation
        return { :ok => false, :error => ex.message }
      ensure
        state[:internal_op] = false
      end
    end


    # Live-apply image transformation parameters from original object states
    def self.apply_scale_by_image( state, params )
      transform_type = params[0].to_s
      orientation    = params[1].to_s
      mult_str       = params[2].to_s.strip
      invert         = params[3].to_s

      is_motion  = transform_type.include?( "Motion" )
      is_scaling = transform_type.include?( "Scaling" ) || !TRANSFORMATION_TYPES.include?( transform_type )

      begin
        s_fac = is_motion ? mult_str.to_l : Float( mult_str )
      rescue ArgumentError, TypeError
        msg = is_motion ? "Enter a valid SketchUp length (e.g. 10' or 500mm)." : "Enter a valid number."
        return { :ok => false, :error => msg }
      end

      if is_scaling && ( s_fac.to_f.nan? || s_fac.to_f.infinite? || s_fac.to_f.abs < MIN_SCALE_FACTOR )
        return { :ok => false, :error => "Multiplier cannot be 0 for scaling." }
      end

      grey_values = self.cached_grey_values( state, orientation )
      factors = grey_values.map do |g|
        scale = ( invert == "Yes" ) ? ( 1.0 - g ) : g
        scale = 0.01 if scale == 0
        scale * s_fac
      end

      return self.apply_object_scales( state, transform_type, factors, [ transform_type, orientation, mult_str, invert ] )
    end


    # Evaluate a single power equation term A * (B * u)^C safely
    def self.eval_power_term( fac, pfa, pow_val, u )
      return 0.0 if fac == 0.0
      val = ( pfa * u ) ** pow_val
      if val.is_a?( Complex ) || ( val.respond_to?( :nan? ) && val.nan? ) || ( val.respond_to?( :infinite? ) && val.infinite? )
        raise ArgumentError, "Undefined power value (negative base with fractional exponent or zero division)."
      end
      return fac * val.to_f
    end


    # Live-apply power equation parameters from original object states
    def self.apply_scale_by_math_power( state, params )
      transform_type = params[0].to_s
      num_strs = params[1..10].map { |v| v.to_s.strip }

      begin
        nums = num_strs.map { |s| Float( s ) }
      rescue ArgumentError, TypeError
        return { :ok => false, :error => "Enter valid numeric values for all equation parameters." }
      end

      x_fac, x_pfa, x_pow, y_fac, y_pfa, y_pow, z_fac, z_pfa, z_pow, off = nums
      bounds_info = state[:bounds_info]
      x_active = bounds_info[:x_dim].abs > 1.0e-6
      y_active = bounds_info[:y_dim].abs > 1.0e-6
      z_active = bounds_info[:z_dim].abs > 1.0e-6

      begin
        factors = state[:items].map do |st|
          scale = 0.0
          scale += self.eval_power_term( x_fac, x_pfa, x_pow, st[:nx] - 0.5 ) if x_active
          scale += self.eval_power_term( y_fac, y_pfa, y_pow, st[:ny] - 0.5 ) if y_active
          scale += self.eval_power_term( z_fac, z_pfa, z_pow, st[:nz] - 0.5 ) if z_active
          scale += off
          scale == 0 ? 0.01 : scale
        end
      rescue ArgumentError => ex
        return { :ok => false, :error => ex.message }
      end

      return self.apply_object_scales( state, transform_type, factors, [ transform_type ] + num_strs )
    end


    # Live-apply sine/cosine equation parameters from original object states
    def self.apply_scale_by_math_sine( state, params )
      transform_type = params[0].to_s
      func_type      = params[1].to_s
      num_strs       = params[2..8].map { |v| v.to_s.strip }

      begin
        nums = num_strs.map { |s| Float( s ) }
      rescue ArgumentError, TypeError
        return { :ok => false, :error => "Enter valid numeric values for all equation parameters." }
      end

      x_fac, x_pfa, y_fac, y_pfa, z_fac, z_pfa, off = nums
      use_cos = ( func_type == "Cosine" )
      bounds_info = state[:bounds_info]
      x_active = bounds_info[:x_dim].abs > 1.0e-6
      y_active = bounds_info[:y_dim].abs > 1.0e-6
      z_active = bounds_info[:z_dim].abs > 1.0e-6

      factors = state[:items].map do |st|
        scale = 0.0
        if x_active
          ang = x_pfa * Math::PI * ( st[:nx] - 0.5 )
          scale += x_fac * ( use_cos ? Math.cos( ang ) : Math.sin( ang ) )
        end
        if y_active
          ang = y_pfa * Math::PI * ( st[:ny] - 0.5 )
          scale += y_fac * ( use_cos ? Math.cos( ang ) : Math.sin( ang ) )
        end
        if z_active
          ang = z_pfa * Math::PI * ( st[:nz] - 0.5 )
          scale += z_fac * ( use_cos ? Math.cos( ang ) : Math.sin( ang ) )
        end
        scale += off
        scale == 0 ? 0.01 : scale
      end

      return self.apply_object_scales( state, transform_type, factors, [ transform_type, func_type ] + num_strs )
    end


    # Restore original object transformations when cancelling live edit
    def self.restore_scale_by_image( state, force_transparent = true )
      return unless state[:applied_once]

      mod = state[:model]
      state[:internal_op] = true
      mod.start_operation( state[:toolname], true, false, force_transparent )
      begin
        state[:items].each do |st|
          e = st[:entity]
          e.transformation = st[:orig_t] if e.valid?
        end
        mod.commit_operation
        Sketchup.status_text = "#{state[:toolname]} | Cancelled"
      rescue Exception
        mod.abort_operation
      ensure
        state[:internal_op] = false
      end
    end


    # Build UI payload for active attractors
    def self.attractor_list_payload( attractors )
      attractors.each_with_index.map do |att, idx|
        label_base = if att.is_a?( Sketchup::ComponentInstance )
                       att.name.empty? ? att.definition.name : att.name
                     else
                       att.name.empty? ? "Group" : att.name
                     end
        { :pid => att.persistent_id, :label => "#{label_base} ##{idx + 1}" }
      end
    end


    # Coalesce observer events onto the next UI tick before touching model geometry
    def self.schedule_attractor_refresh( state )
      return if state[:handled_close] || state[:refresh_pending]
      state[:refresh_pending] = true
      UI.start_timer( 0.02, false ) do
        state[:refresh_pending] = false
        next if state[:handled_close] || !state[:dlg] || !state[:dlg].visible?
        self.refresh_attractors_from_model( state )
      end
    end


    # Return reference point for an attractor entity
    def self.attractor_origin( att )
      att.is_a?( Sketchup::ComponentInstance ) ? att.transformation.origin : att.bounds.center
    end


    # Safely check whether a Sketchup::Entities collection's parent is still valid
    def self.entities_alive?( entities )
      return false unless entities
      parent = entities.parent
      return false unless parent
      parent.respond_to?( :valid? ) ? parent.valid? : true
    rescue Exception
      false
    end


    # Reconcile tracked attractors with active_entities and live-update target objects if changed
    def self.refresh_attractors_from_model( state, force = false )
      mod = state[:model]
      entities = state[:entities]
      return unless self.entities_alive?( entities )

      resolved = []
      seen_pids = {}
      ent_cache = state[:attractor_entities]

      state[:attractor_pids].each do |pid|
        next if seen_pids[pid]
        ent = ent_cache[pid]
        unless ent && ent.valid?
          ent = mod.find_entity_by_persistent_id( pid )
          ent_cache[pid] = ent if ent && ent.valid?
        end
        next unless ent && ent.valid? && ent.parent == entities.parent
        next if state[:item_lookup][ent]
        resolved << ent
        seen_pids[pid] = true
      end

      snapshot = resolved.map { |a| [ a.persistent_id, self.attractor_origin( a ).to_a ] }
      return if !force && snapshot == state[:last_attractor_snapshot]

      state[:last_attractor_snapshot] = snapshot
      state[:attractors] = resolved
      state[:attractor_lookup] = {}
      resolved.each { |a| state[:attractor_lookup][a] = true }

      if state[:dlg] && state[:dlg].visible?
        payload = self.attractor_list_payload( resolved )
        state[:dlg].execute_script( "window.setAttractors(#{JSON.generate( payload )})" )
      end

      res = self.apply_scale_by_attractor( state, state[:current_params], !force )
      if state[:dlg] && state[:dlg].visible?
        state[:dlg].execute_script( "window.setError(#{JSON.generate( res[:error] )})" )
      end
    end


    # Live-apply attractor-based transformations from original object states
    def self.apply_scale_by_attractor( state, params, merge_undo = false )
      transform_type = params[0].to_s
      dist_str       = params[1].to_s.strip
      falloff        = params[2].to_s
      att_type       = params[3].to_s
      mult_str       = params[4].to_s.strip

      is_motion  = transform_type.include?( "Motion" )
      is_scaling = transform_type.include?( "Scaling" ) || !TRANSFORMATION_TYPES.include?( transform_type )

      begin
        att_val = dist_str.to_l
      rescue ArgumentError, TypeError
        return { :ok => false, :error => "Enter a valid SketchUp length for Attraction Distance (e.g. 10')." }
      end

      if att_val.to_f <= 1.0e-6
        return { :ok => false, :error => "Attraction Distance must be greater than 0." }
      end

      begin
        s_fac = is_motion ? mult_str.to_l : Float( mult_str )
      rescue ArgumentError, TypeError
        msg = is_motion ? "Enter a valid SketchUp length (e.g. 10' or 500mm)." : "Enter a valid number for Multiplier."
        return { :ok => false, :error => msg }
      end

      if is_scaling && ( s_fac.to_f.nan? || s_fac.to_f.infinite? || s_fac.to_f.abs < MIN_SCALE_FACTOR )
        return { :ok => false, :error => "Multiplier cannot be 0 for scaling." }
      end

      saved = [ transform_type, dist_str, falloff, att_type, mult_str ]
      state[:current_params] = saved

      valid_origins = state[:attractors].select( &:valid? ).map { |a| self.attractor_origin( a ) }
      if valid_origins.empty?
        if state[:applied_once]
          self.restore_scale_by_image( state, true )
          state[:applied_once] = false
        end
        Sketchup.status_text = "#{state[:toolname]} | Select attractors in SketchUp and click Add Selected"
        return { :ok => true, :error => nil }
      end

      power = case falloff
              when "Root"   then 0.5
              when "Square" then 2.0
              else               1.0
              end
      denom = att_val.to_f ** power

      factors = state[:items].map do |st|
        cen = st[:orig_cen]
        min_dist = Float::INFINITY
        valid_origins.each do |a_pos|
          d = a_pos.distance( cen )
          min_dist = d if d < min_dist
        end

        scale = ( min_dist ** power ) / denom
        if att_type == "Increase"
          scale = ( scale < 1.0e-4 ) ? 10000.0 : ( 1.0 / scale )
        end
        scale = 0.01 if scale == 0
        scale * s_fac
      end

      return self.apply_object_scales( state, transform_type, factors, saved, merge_undo )
    end


    # Live-apply push/pull face extrusions from image grayscale
    def self.apply_pushpull_by_image( state, params )
      min_str     = params[0].to_s.strip
      max_str     = params[1].to_s.strip
      create_new  = params[2].to_s
      orientation = params[3].to_s
      invert      = params[4].to_s

      begin
        min_pp = min_str.to_l
        max_pp = max_str.to_l
      rescue ArgumentError, TypeError
        return { :ok => false, :error => "Enter valid SketchUp lengths (e.g. 0, 1', 500mm)." }
      end

      grey_values = self.cached_grey_values( state, orientation )
      self.undo_preview_if_needed( state )

      mod = state[:model]
      new_faces_flag = ( create_new == "Yes" )
      targets = []

      state[:items].each_with_index do |st, idx|
        face = st[:face]
        unless face && face.valid?
          face = mod.find_entity_by_persistent_id( st[:face_pid] )
        end
        next unless face && face.valid?

        scale = ( invert == "Yes" ) ? ( 1.0 - grey_values[idx] ) : grey_values[idx]
        scale = 0.01 if scale == 0
        dist = min_pp + scale * ( max_pp - min_pp )
        next if dist.abs < 1.0e-6

        targets << [ face, dist ]
      end

      if targets.empty?
        state[:current_params] = [ min_str, max_str, create_new, orientation, invert ]
        Sketchup.status_text = "#{state[:toolname]} | No extrusion (0 distance)"
        return { :ok => true }
      end

      state[:internal_op] = true
      mod.start_operation( state[:toolname], true )

      begin
        targets.each do |face, dist|
          next unless face.valid?
          face.pushpull( dist, new_faces_flag )
        end
        mod.commit_operation
        state[:applied_once] = true
        state[:can_undo_preview] = true
        state[:current_params] = [ min_str, max_str, create_new, orientation, invert ]
        Sketchup.status_text = "#{state[:toolname]} | Extruded #{targets.length} faces"
        return { :ok => true }
      rescue Exception => ex
        mod.abort_operation
        return { :ok => false, :error => ex.message }
      ensure
        state[:internal_op] = false
      end
    end


    # Live-apply vertex translations from image grayscale
    def self.apply_vertices_by_image( state, params )
      x_str       = params[0].to_s.strip
      y_str       = params[1].to_s.strip
      z_str       = params[2].to_s.strip
      orientation = params[3].to_s
      invert      = params[4].to_s

      begin
        max_x = x_str.to_l
        max_y = y_str.to_l
        max_z = z_str.to_l
      rescue ArgumentError, TypeError
        return { :ok => false, :error => "Enter valid SketchUp lengths (e.g. 0, 1', 500mm)." }
      end

      grey_values = self.cached_grey_values( state, orientation )
      self.undo_preview_if_needed( state )

      mod = state[:model]
      valid_verts = []
      vectors = []
      has_motion = false

      state[:items].each_with_index do |st, idx|
        edge = st[:edge]
        unless edge && edge.valid?
          edge = mod.find_entity_by_persistent_id( st[:edge_pid] )
        end
        next unless edge && edge.valid?

        v = ( st[:end_idx] == 0 ) ? edge.start : edge.end
        next unless v && v.valid?

        scale = ( invert == "Yes" ) ? ( 1.0 - grey_values[idx] ) : grey_values[idx]
        scale = 0.01 if scale == 0
        vec = Geom::Vector3d.new( scale * max_x, scale * max_y, scale * max_z )
        has_motion = true if vec.length >= 1.0e-6

        valid_verts << v
        vectors << vec
      end

      if !has_motion || valid_verts.empty?
        state[:current_params] = [ x_str, y_str, z_str, orientation, invert ]
        Sketchup.status_text = "#{state[:toolname]} | No vertex motion"
        return { :ok => true }
      end

      state[:internal_op] = true
      mod.start_operation( state[:toolname], true )

      begin
        mod.active_entities.transform_by_vectors( valid_verts, vectors )
        mod.commit_operation
        state[:applied_once] = true
        state[:can_undo_preview] = true
        state[:current_params] = [ x_str, y_str, z_str, orientation, invert ]
        Sketchup.status_text = "#{state[:toolname]} | Moved #{valid_verts.length} vertices"
        return { :ok => true }
      rescue Exception => ex
        mod.abort_operation
        return { :ok => false, :error => ex.message }
      ensure
        state[:internal_op] = false
      end
    end


    # Shared launcher for live-edit HtmlDialog workflows (image-based or equation-based)
    def self.launch_image_live_dialog( opts )
      html_path = File.join( File.dirname( __FILE__ ), opts[:html_file] )
      unless File.exist?( html_path )
        UI.messagebox "Dialog file not found: #{html_path}"
        return
      end

      # Close any previously open live-edit dialog cleanly
      if @active_image_dlg && @active_image_dlg.visible?
        @active_image_dlg.close
      end

      require_image = opts.key?( :require_image ) ? opts[:require_image] : true
      f = nil
      ir = nil

      if require_image
        # Ask for an image file first
        f = UI.openpanel 'Select an image file', '', 'Image Files|*.jpg;*.jpeg;*.png;*.bmp;*.tif;*.tiff;||'
        return if f.nil?

        begin
          ir = self.load_image_rep( f )
        rescue Exception => e
          UI.messagebox "Couldn't load image! Error: #{e}"
          return
        end
      end

      mod = opts[:model]
      method_key = opts[:method_key]
      default_params = opts[:defaults]
      saved_params = Sketchup.read_default( @extname, method_key, default_params )
      initial_params = ( saved_params.is_a?( Array ) && saved_params.length == default_params.length ) ? saved_params.map( &:to_s ) : default_params.dup

      state = {
        :model => mod,
        :toolname => opts[:toolname],
        :items => opts[:items],
        :bounds_info => opts[:bounds_info],
        :image_path => f,
        :ir => ir,
        :applied_once => false,
        :can_undo_preview => false,
        :internal_op => false,
        :handled_close => false,
        :current_params => initial_params.dup,
        :grey_cache_key => nil,
        :grey_values => nil
      }

      observer = nil
      if opts[:use_undo_preview]
        observer = ImagePreviewModelObserver.new( state )
        mod.add_observer( observer )
      end

      orientations = [ "RED-GREEN (x-y)", "RED-BLUE (x-z)", "GREEN-BLUE (y-z)" ]
      unit_info = self.model_unit_info( mod, opts[:max_dim] )

      dlg = UI::HtmlDialog.new(
        :dialog_title => opts[:toolname],
        :preferences_key => opts[:preferences_key],
        :scrollable => true,
        :resizable => true,
        :width => opts[:width] || 360,
        :height => opts[:height] || 480,
        :min_width => 320,
        :min_height => 400,
        :style => UI::HtmlDialog::STYLE_DIALOG
      )
      @active_image_dlg = dlg

      dlg.add_action_callback( "ready" ) do |_ctx|
        init_payload = {
          :orientations => orientations,
          :defaults => default_params,
          :params => state[:current_params],
          :count => state[:items].length,
          :unit_info => unit_info
        }
        if require_image
          init_payload[:image] = self.image_preview_payload( state[:image_path], state[:ir] )
        end
        init_payload.merge!( opts[:extra_init] ) if opts[:extra_init]
        dlg.execute_script( "window.initDialog(#{JSON.generate( init_payload )})" )
        res = opts[:apply_proc].call( state, state[:current_params] )
        dlg.execute_script( "window.setError(#{JSON.generate( res[:error] )})" )
      end

      dlg.add_action_callback( "update" ) do |_ctx, json_str|
        begin
          params = JSON.parse( json_str.to_s )
          res = opts[:apply_proc].call( state, params )
          dlg.execute_script( "window.setError(#{JSON.generate( res[:error] )})" )
        rescue Exception => ex
          dlg.execute_script( "window.setError(#{JSON.generate( ex.message )})" )
        end
      end

      dlg.add_action_callback( "change_image" ) do |_ctx|
        new_f = UI.openpanel 'Select an image file', File.dirname( state[:image_path] ), 'Image Files|*.jpg;*.jpeg;*.png;*.bmp;*.tif;*.tiff;||'
        next if new_f.nil?
        begin
          new_ir = self.load_image_rep( new_f )
          state[:image_path] = new_f
          state[:ir] = new_ir
          state[:grey_cache_key] = nil
          img_payload = self.image_preview_payload( new_f, new_ir )
          dlg.execute_script( "window.setImageInfo(#{JSON.generate( img_payload )})" )
          res = opts[:apply_proc].call( state, state[:current_params] )
          dlg.execute_script( "window.setError(#{JSON.generate( res[:error] )})" )
        rescue Exception => ex
          UI.messagebox "Couldn't load image! Error: #{ex}"
        end
      end

      dlg.add_action_callback( "done" ) do |_ctx, json_str|
        begin
          params = JSON.parse( json_str.to_s ).map( &:to_s )
          if !state[:applied_once] || params != state[:current_params]
            res = opts[:apply_proc].call( state, params )
            if !res[:ok]
              dlg.execute_script( "window.setError(#{JSON.generate( res[:error] )})" )
              next
            end
          end
        rescue Exception => ex
          dlg.execute_script( "window.setError(#{JSON.generate( ex.message )})" )
          next
        end

        Sketchup.write_default( @extname, method_key, state[:current_params].map { |s| s.gsub( '"', '' ) } )
        state[:handled_close] = true
        dlg.close
      end

      dlg.add_action_callback( "cancel" ) do |_ctx|
        opts[:cancel_proc].call( state )
        state[:handled_close] = true
        dlg.close
      end

      self.register_footer_callbacks( dlg )

      dlg.set_on_closed do
        mod.remove_observer( observer ) if observer
        if !state[:handled_close] && state[:applied_once]
          Sketchup.write_default( @extname, method_key, state[:current_params].map { |s| s.gsub( '"', '' ) } )
        end
        @active_image_dlg = nil if @active_image_dlg == dlg
      end

      dlg.set_file( html_path )
      dlg.show
      dlg.center
    end


    # ==================


    def self.scale_by_image
    # Scale objects based on image grayscale (choose image first, live-edit via dialog)

        # Give warning where ImageRep isn't available
        if Sketchup.version.to_i < 18
            UI.messagebox "This tool works only with SketchUp 2018 and newer."
            return
        end

        mod = Sketchup.active_model
        toolname = "Transform Objects by Image"

        collected = self.collect_object_states( mod.selection )
        unless collected
            UI.messagebox "Select several objects (groups or component instances) first."
            return
        end

        bounds_info = collected[:bounds_info]
        self.launch_image_live_dialog(
          :model => mod,
          :toolname => toolname,
          :method_key => __method__.to_s,
          :html_file => "scale_by_image.html",
          :preferences_key => "AS_ScaleBy_Image",
          :items => collected[:items],
          :bounds_info => bounds_info,
          :max_dim => bounds_info[:max_dim],
          :defaults => [ "Uniform Scaling", "RED-GREEN (x-y)", "2", "No" ],
          :extra_init => { :transforms => TRANSFORMATION_TYPES },
          :use_undo_preview => false,
          :width => 360,
          :height => 475,
          :apply_proc => lambda { |state, params| self.apply_scale_by_image( state, params ) },
          :cancel_proc => lambda { |state| self.restore_scale_by_image( state ) }
        )

    end  # scale_by_image
    
    
    # ==================
    
    
    def self.scale_by_attractor
    # Scale objects based on proximity to attractors (live-edit dialog + live attractor tracking)

        if Sketchup.version.to_i < 17
            UI.messagebox "This tool works only with SketchUp 2017 and newer."
            return
        end

        mod = Sketchup.active_model
        entities = mod.active_entities
        sel = mod.selection

        toolname = "Transform Objects by Attractors"

        collected = self.collect_object_states( sel )

        unless collected
            UI.messagebox "Select several objects (groups or component instances) first."
            return
        end

        html_path = File.join( File.dirname( __FILE__ ), "scale_by_attractor.html" )
        unless File.exist?( html_path )
            UI.messagebox "Dialog file not found: #{html_path}"
            return
        end

        if @active_image_dlg && @active_image_dlg.visible?
            @active_image_dlg.close
        end

        method_key = __method__.to_s
        default_params = [ "Uniform Scaling", "10'", "Linear", "Decrease", "2" ]
        saved_params = Sketchup.read_default( @extname, method_key, default_params )
        initial_params = ( saved_params.is_a?( Array ) && saved_params.length == default_params.length ) ? saved_params.map( &:to_s ) : default_params.dup

        item_lookup = {}
        collected[:items].each { |st| item_lookup[st[:entity]] = true }

        bounds_info = collected[:bounds_info]
        unit_info = self.model_unit_info( mod, bounds_info[:max_dim] )

        state = {
          :model => mod,
          :entities => entities,
          :toolname => toolname,
          :items => collected[:items],
          :item_lookup => item_lookup,
          :bounds_info => bounds_info,
          :attractors => [],
          :attractor_pids => [],
          :attractor_entities => {},
          :attractor_lookup => {},
          :last_attractor_snapshot => [],
          :applied_once => false,
          :internal_op => false,
          :refresh_pending => false,
          :handled_close => false,
          :current_params => initial_params.dup,
          :dlg => nil
        }

        ent_observer = AttractorEntitiesObserver.new( state )
        mod_observer = AttractorModelObserver.new( state )
        entities.add_observer( ent_observer )
        mod.add_observer( mod_observer )

        dlg = UI::HtmlDialog.new(
          :dialog_title => toolname,
          :preferences_key => "AS_ScaleBy_Attractor",
          :scrollable => true,
          :resizable => true,
          :width => 370,
          :height => 570,
          :min_width => 330,
          :min_height => 460,
          :style => UI::HtmlDialog::STYLE_DIALOG
        )
        state[:dlg] = dlg
        @active_image_dlg = dlg

        dlg.add_action_callback( "ready" ) do |_ctx|
            init_payload = {
              :transforms => TRANSFORMATION_TYPES,
              :defaults => default_params,
              :params => state[:current_params],
              :count => state[:items].length,
              :unit_info => unit_info,
              :attractors => self.attractor_list_payload( state[:attractors] )
            }
            dlg.execute_script( "window.initDialog(#{JSON.generate( init_payload )})" )
            res = self.apply_scale_by_attractor( state, state[:current_params], false )
            dlg.execute_script( "window.setError(#{JSON.generate( res[:error] )})" )
        end

        dlg.add_action_callback( "update" ) do |_ctx, json_str|
            begin
                params = JSON.parse( json_str.to_s )
                res = self.apply_scale_by_attractor( state, params, false )
                dlg.execute_script( "window.setError(#{JSON.generate( res[:error] )})" )
            rescue Exception => ex
                dlg.execute_script( "window.setError(#{JSON.generate( ex.message )})" )
            end
        end

        dlg.add_action_callback( "add_selected" ) do |_ctx|
            begin
                added = false
                candidates = []
                candidates.push( *mod.selection.grep( Sketchup::ComponentInstance ) )
                candidates.push( *mod.selection.grep( Sketchup::Group ) )
                candidates.each do |ent|
                    next if state[:item_lookup][ent]
                    next unless ent.parent == entities.parent
                    pid = ent.persistent_id
                    state[:attractor_entities][pid] = ent
                    unless state[:attractor_pids].include?( pid )
                        state[:attractor_pids] << pid
                        added = true
                    end
                end
                if added
                    self.refresh_attractors_from_model( state, true )
                else
                    dlg.execute_script( "window.setError(#{JSON.generate( 'Select one or more non-target components or groups in SketchUp first.' )})" )
                end
            rescue Exception => ex
                dlg.execute_script( "window.setError(#{JSON.generate( ex.message )})" )
            end
        end

        dlg.add_action_callback( "remove_selected" ) do |_ctx|
            begin
                removed = false
                mod.selection.each do |ent|
                    next unless ent.respond_to?( :persistent_id )
                    pid = ent.persistent_id
                    if state[:attractor_pids].delete( pid )
                        state[:attractor_entities].delete( pid )
                        removed = true
                    end
                end
                if removed
                    self.refresh_attractors_from_model( state, true )
                else
                    dlg.execute_script( "window.setError(#{JSON.generate( 'Select an active attractor in SketchUp to remove it, or click × on a chip.' )})" )
                end
            rescue Exception => ex
                dlg.execute_script( "window.setError(#{JSON.generate( ex.message )})" )
            end
        end

        dlg.add_action_callback( "remove_attractor" ) do |_ctx, pid_str|
            begin
                pid = pid_str.to_i
                state[:attractor_pids].delete( pid )
                state[:attractor_entities].delete( pid )
                self.refresh_attractors_from_model( state, true )
            rescue Exception => ex
                dlg.execute_script( "window.setError(#{JSON.generate( ex.message )})" )
            end
        end

        dlg.add_action_callback( "select_attractor" ) do |_ctx, pid_str|
            begin
                pid = pid_str.to_i
                ent = state[:attractor_entities][pid]
                ent = mod.find_entity_by_persistent_id( pid ) unless ent && ent.valid?
                if ent && ent.valid?
                    mod.selection.clear
                    mod.selection.add( ent )
                end
            rescue Exception => ex
                dlg.execute_script( "window.setError(#{JSON.generate( ex.message )})" )
            end
        end

        dlg.add_action_callback( "done" ) do |_ctx, json_str|
            if state[:attractors].empty?
                dlg.execute_script( "window.setError(#{JSON.generate( 'Add at least one attractor first, or click Cancel.' )})" )
                next
            end
            begin
                params = JSON.parse( json_str.to_s ).map( &:to_s )
                if !state[:applied_once] || params != state[:current_params]
                    res = self.apply_scale_by_attractor( state, params, false )
                    if !res[:ok]
                        dlg.execute_script( "window.setError(#{JSON.generate( res[:error] )})" )
                        next
                    end
                end
            rescue Exception => ex
                dlg.execute_script( "window.setError(#{JSON.generate( ex.message )})" )
                next
            end

            Sketchup.write_default( @extname, method_key, state[:current_params].map { |s| s.gsub( '"', '' ) } )
            state[:handled_close] = true
            dlg.close
        end

        dlg.add_action_callback( "cancel" ) do |_ctx|
            self.restore_scale_by_image( state, true )
            state[:handled_close] = true
            dlg.close
        end

        self.register_footer_callbacks( dlg )

        dlg.set_on_closed do
            entities.remove_observer( ent_observer ) if self.entities_alive?( entities )
            mod.remove_observer( mod_observer ) if mod && ( !mod.respond_to?( :valid? ) || mod.valid? )
            if !state[:handled_close] && state[:applied_once]
                Sketchup.write_default( @extname, method_key, state[:current_params].map { |s| s.gsub( '"', '' ) } )
            end
            state[:handled_close] = true
            @active_image_dlg = nil if @active_image_dlg == dlg
        end

        dlg.set_file( html_path )
        dlg.show
        dlg.center

    end  # scale_by_attractor
    
    
    # ==================
    
    
    def self.pushpull_by_image
    # Push/pull faces based on image grayscale (choose image first, live-edit via dialog)

        # Give warning where ImageRep isn't available
        if Sketchup.version.to_i < 18
            UI.messagebox "This tool works only with SketchUp 2018 and newer."
            return
        end

        mod = Sketchup.active_model
        sel = mod.selection

        toolname = "Push/Pull Faces by Image"

        # Get all faces from selection
        all_faces = sel.grep( Sketchup::Face )

        if all_faces.empty?
            UI.messagebox "Select several faces first."
            return
        end

        bounds_info = self.compute_bounds_info( all_faces )
        face_items = all_faces.map do |face|
            coords = self.normalize_point( face.bounds.center, bounds_info )
            {
              :face => face,
              :face_pid => face.persistent_id,
              :nx => coords[:nx],
              :ny => coords[:ny],
              :nz => coords[:nz]
            }
        end

        self.launch_image_live_dialog(
          :model => mod,
          :toolname => toolname,
          :method_key => __method__.to_s,
          :html_file => "pushpull_by_image.html",
          :preferences_key => "AS_ScaleBy_PushPullByImage",
          :items => face_items,
          :max_dim => bounds_info[:max_dim],
          :defaults => [ "0", "1'", "Yes", "RED-GREEN (x-y)", "No" ],
          :use_undo_preview => true,
          :width => 360,
          :height => 495,
          :apply_proc => lambda { |state, params| self.apply_pushpull_by_image( state, params ) },
          :cancel_proc => lambda do |state|
            self.undo_preview_if_needed( state )
            Sketchup.status_text = "#{state[:toolname]} | Cancelled"
          end
        )

    end  # pushpull_by_image


    # ==================


    def self.vertices_by_image
    # Move vertices based on image grayscale (choose image first, live-edit via dialog)

        # Give warning where ImageRep isn't available
        if Sketchup.version.to_i < 18
            UI.messagebox "This tool works only with SketchUp 2018 and newer."
            return
        end

        mod = Sketchup.active_model
        sel = mod.selection

        toolname = "Move Vertices by Image"

        # Get all selected edges (and faces if we have some)
        all_edges = sel.grep( Sketchup::Edge )
        all_faces = sel.grep( Sketchup::Face )

        if all_edges.empty?
            UI.messagebox "Select several edges (and faces if connected) first (their vertices will be moved)."
            return
        end

        bounds_info = self.compute_bounds_info( all_edges + all_faces )
        seen_verts = {}
        vertex_items = []

        all_edges.each do |edge|
            edge_pid = edge.persistent_id
            [ [ edge.start, 0 ], [ edge.end, 1 ] ].each do |v, end_idx|
                next if seen_verts[v]
                seen_verts[v] = true
                coords = self.normalize_point( v.position, bounds_info )
                vertex_items << {
                  :edge => edge,
                  :edge_pid => edge_pid,
                  :end_idx => end_idx,
                  :nx => coords[:nx],
                  :ny => coords[:ny],
                  :nz => coords[:nz]
                }
            end
        end

        self.launch_image_live_dialog(
          :model => mod,
          :toolname => toolname,
          :method_key => __method__.to_s,
          :html_file => "vertices_by_image.html",
          :preferences_key => "AS_ScaleBy_VerticesByImage",
          :items => vertex_items,
          :max_dim => bounds_info[:max_dim],
          :defaults => [ "0", "0", "1'", "RED-GREEN (x-y)", "No" ],
          :use_undo_preview => true,
          :width => 360,
          :height => 535,
          :apply_proc => lambda { |state, params| self.apply_vertices_by_image( state, params ) },
          :cancel_proc => lambda do |state|
            self.undo_preview_if_needed( state )
            Sketchup.status_text = "#{state[:toolname]} | Cancelled"
          end
        )

    end  # vertices_by_image    
    
    
    # ==================
    
    
    def self.scale_by_math_power
    # Scale objects based on a power equation (live-edit via dialog)

        if Sketchup.version.to_i < 17
            UI.messagebox "This tool works only with SketchUp 2017 and newer."
            return
        end

        mod = Sketchup.active_model
        toolname = "Transform Objects by Power Equation"

        collected = self.collect_object_states( mod.selection )
        unless collected
            UI.messagebox "Select several objects (groups or component instances) first."
            return
        end

        bounds_info = collected[:bounds_info]
        active_axes = {
          :x => bounds_info[:x_dim].abs > 1.0e-6,
          :y => bounds_info[:y_dim].abs > 1.0e-6,
          :z => bounds_info[:z_dim].abs > 1.0e-6
        }

        self.launch_image_live_dialog(
          :model => mod,
          :toolname => toolname,
          :method_key => __method__.to_s,
          :html_file => "scale_by_math_power.html",
          :preferences_key => "AS_ScaleBy_MathPower",
          :require_image => false,
          :items => collected[:items],
          :bounds_info => bounds_info,
          :max_dim => bounds_info[:max_dim],
          :defaults => [ "Uniform Scaling", "1", "2", "2", "1", "2", "2", "0", "0", "0", "0" ],
          :extra_init => { :transforms => TRANSFORMATION_TYPES, :active_axes => active_axes },
          :use_undo_preview => false,
          :width => 370,
          :height => 565,
          :apply_proc => lambda { |state, params| self.apply_scale_by_math_power( state, params ) },
          :cancel_proc => lambda { |state| self.restore_scale_by_image( state ) }
        )

    end  # scale_by_math_power


    # ==================


    def self.scale_by_math_sine
    # Scale objects based on a sine/cosine equation (live-edit via dialog)

        if Sketchup.version.to_i < 17
            UI.messagebox "This tool works only with SketchUp 2017 and newer."
            return
        end

        mod = Sketchup.active_model
        toolname = "Transform Objects by Sine/Cosine Equation"

        collected = self.collect_object_states( mod.selection )
        unless collected
            UI.messagebox "Select several objects (groups or component instances) first."
            return
        end

        bounds_info = collected[:bounds_info]
        active_axes = {
          :x => bounds_info[:x_dim].abs > 1.0e-6,
          :y => bounds_info[:y_dim].abs > 1.0e-6,
          :z => bounds_info[:z_dim].abs > 1.0e-6
        }

        self.launch_image_live_dialog(
          :model => mod,
          :toolname => toolname,
          :method_key => __method__.to_s,
          :html_file => "scale_by_math_sine.html",
          :preferences_key => "AS_ScaleBy_MathSine",
          :require_image => false,
          :items => collected[:items],
          :bounds_info => bounds_info,
          :max_dim => bounds_info[:max_dim],
          :defaults => [ "Uniform Scaling", "Sine", "1", "1", "1", "1", "0", "0", "0" ],
          :extra_init => { :transforms => TRANSFORMATION_TYPES, :active_axes => active_axes },
          :use_undo_preview => false,
          :width => 370,
          :height => 585,
          :apply_proc => lambda { |state, params| self.apply_scale_by_math_sine( state, params ) },
          :cancel_proc => lambda { |state| self.restore_scale_by_image( state ) }
        )

    end  # scale_by_math_sine    


    # ==================
    
    
    # Register shared footer link callbacks on an HtmlDialog
    def self.register_footer_callbacks( dlg )
      dlg.add_action_callback( "open_website" ) do |_ctx|
        UI.openURL( "https://alexschreyer.net/projects/sketchup-extensions/" )
      end

      dlg.add_action_callback( "open_help" ) do |_ctx|
        self.show_help
      end

      dlg.add_action_callback( "open_support" ) do |_ctx|
        UI.openURL( "https://alexschreyer.net/support" )
      end
    end


    def self.show_url( title , url )
    # Show website either as a WebDialog or HtmlDialog
    
      if Sketchup.version.to_f < 17 then   # Use old dialog
        @dlg = UI::WebDialog.new( title , true ,
          title.gsub(/\s+/, "_") , 1000 , 600 , 100 , 100 , true);
        @dlg.navigation_buttons_enabled = false
        @dlg.set_url( url )
        @dlg.show      
      else   #Use new dialog
        @dlg = UI::HtmlDialog.new( { :dialog_title => title, :width => 1000, :height => 600,
          :style => UI::HtmlDialog::STYLE_DIALOG, :preferences_key => title.gsub(/\s+/, "_") } )
        @dlg.set_url( url )
        @dlg.show
        @dlg.center
      end  
    
    end    


    def self.show_help
    # Browse news using webdialog
    
      show_url( @exttitle , "https://alexschreyer.net/projects/scale-by-image-equation-tools-extension-for-sketchup/" ) 

    end # show_help


    # ==================


    if !file_loaded?(__FILE__)

        tools = []
        tools << [ "Transform Objects by Image" , "scale_by_image" , "Select several objects (groups or component instances) first, then choose an image to live-edit transformations." ]
        tools << [ "Transform Objects by Attractors" , "scale_by_attractor" , "Select several objects (groups or component instances) first, then add/remove/move attractors and live-edit parameters." ]
        tools << [ "Transform Objects by Power Equation" , "scale_by_math_power" , "Select several objects (groups or component instances) first to live-edit power equation transformations." ]
        tools << [ "Transform Objects by Sine/Cosine Equation" , "scale_by_math_sine" , "Select several objects (groups or component instances) first to live-edit sine/cosine transformations." ]
        tools << [ "" , "" , "" ]
        tools << [ "Push/Pull Faces by Image" , "pushpull_by_image" , "Select several faces first, then choose an image to live-edit extrusions." ]
        tools << [ "Move Vertices by Image" , "vertices_by_image" , "Select several edges (and faces if connected) first, then choose an image to live-edit vertex motion." ]

        # Add to the SketchUp Extensions menu and create a toolbar
        menu = UI.menu( "Tools" ).add_submenu( @exttitle )
        toolbar = UI::Toolbar.new @exttitle 
        
        # Get icon file extension
        sm = lg = ""    
        RUBY_PLATFORM =~ /darwin/ ? ext = "pdf" : ext = "svg"
        if Sketchup.version.to_i < 16  
            ext = "png"
            sm = "_sm"
            lg = "_lg"
        end     
        
        # Add them all to menu and toolbar
        tools.each { |t|
        
            if ( t[0] != "" )

                cmd = UI::Command.new( t[0] ) { self.send( t[1] ) }
                cmd.small_icon = File.join( @extdir , @extname , "icons" , t[1] + "#{sm}.#{ext}")
                cmd.large_icon = File.join( @extdir , @extname , "icons" , t[1] + "#{lg}.#{ext}")
                cmd.tooltip = t[0]
                cmd.status_bar_text = t[2]
                menu.add_item cmd
                toolbar.add_item cmd    
                
            else
            
                menu.add_separator
                toolbar.add_separator
            
            end

        }        

        # And a link to get help only to the menu
        menu.add_separator
        menu.add_item( "Help" ) { self.show_help }
        menu.add_item( "Support This Extension" ) { UI.openURL( "https://alexschreyer.net/support" ) }
        
        
        # Don't forget to show the toolbar
        toolbar.show

        # Let Ruby know we have loaded this file
        file_loaded(__FILE__)

    end # if


    # ==================


  end # module AS_ScaleBy

end # module AS_Extensions


# ==================
