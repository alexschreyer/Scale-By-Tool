=begin

Copyright 2020-2026, Alexander C. Schreyer
All rights reserved

THIS SOFTWARE IS PROVIDED 'AS IS' AND WITHOUT ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, WITHOUT LIMITATION, THE IMPLIED WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE, AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHOR OR ANY COPYRIGHT HOLDER BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY ARISING FROM, OUT OF OR IN CONNECTION WITH THIS SOFTWARE OR THE USE OR OTHER DEALINGS IN THIS SOFTWARE.

WHERE APPLICABLE, THIRD-PARTY MATERIALS AND THIRD-PARTY PLATFORMS ARE PROVIDED 'AS IS' AND THE USER OF THIS SOFTWARE ASSUMES ALL RISK AND LIABILITY REGARDING ANY USE OF (OR RESULTS OBTAINED THROUGH) THIRD-PARTY MATERIALS OR THIRD-PARTY PLATFORMS.

License:        GPL (https://www.gnu.org/licenses/gpl-3.0.html)

Author :        Alexander Schreyer, www.alexschreyer.net, mail@alexschreyer.net

Website:        https://alexschreyer.net/projects/scale-by-image-equation-tools-extension-for-sketchup/

Name :          Scale By Tools

Version:        2.0.1

Date :          12/17/2026

Description :   A set of tools to scale/move/rotate several objects/faces/vertices based on an image, attractors, or a mathematical formula (power or sine/cosine).
                
                This extension combines several of my scripts from my book and sketchupfordesign.com.

Compatibility:  SketchUp 2017 and newer (SketchUp 2018+ required for image-based tools).

Usage :         Tools > Scale By Tools
                or Scale By Tools toolbar

History:        1.0 (7/2/2020):
                - Initial release
                1.1 (unreleased):
                - Added warning for pre-2018 users
                - Added missing toolbar icons (mac, old win)                
                1.1.1 (unreleased):
                - Distance parameter now converts as length
                - New function: Scale by attractors
                1.1.2 (unreleased):
                - Attractor/image/equation transformations are now based on component/group coordinate system
                - Made this clearer in the dialogs, too
                1.1.3 (7/13/2020):
                - Fix for inch-saving bug in preferences
                1.2 (10/3/2025):
                - Added an option to invert images
                - Fix for zero scale factor bug
                2.0 (12/12/2026):
                - Made all tools live and interactive with respective dialogs that show the parameters and images visually
                - Changed the attractor logic. User can now select in dialog and there's no need to name attractors "A" anymore
                - Added dark mode based on user's computer settings (via CSS selector)
                - Hardened the logic that prevents zero on invalid sizes
                - Added more validation and error reporting
                - Added a support button
                2.0.1 (12/17/2026):
                - Omitted .rb in extension loader path for encryption compatibility
                - Replaced JSON.generate on strings/nil with .dump in execute_script for Ruby 2.2 compatibility
                - Added Reset Extension Settings menu item with confirmation prompt
                - Changed toolbar.show to toolbar.restore to preserve user toolbar state
                - Removed legacy WebDialog fallback and prevented duplicate Help dialogs
                - Replaced rescue Exception with rescue StandardError and standardized UTF-8 path handling
                - Consolidated shared dialog lifecycle logic, 2-space indentation, and method banners
                - Aligned dialog CSS palette with Trimble Modus semantic colors


=end


# ========================


require 'sketchup'
require 'extensions'


# ========================


module AS_Extensions

  module AS_ScaleBy
  
    @extversion           = "2.0.1"
    @exttitle             = "Scale By Tools"
    @extname              = "as_scaleby"
    
    @extdir = File.dirname(__FILE__).dup
    @extdir.force_encoding('UTF-8') if @extdir.respond_to?(:force_encoding)
    
    loader = File.join( @extdir , @extname , "as_scaleby" )
   
    extension             = SketchupExtension.new( @exttitle , loader )
    extension.copyright   = "Copyright 2020-#{Time.now.year} Alexander C. Schreyer"
    extension.creator     = "Alexander C. Schreyer, www.alexschreyer.net"
    extension.version     = @extversion
    extension.description = "A set of tools to scale/move/rotate several objects/faces/vertices based on an image, attractors, or a mathematical formula (power or sine/cosine)."
    
    Sketchup.register_extension( extension , true )
         
  end  # module AS_ScaleBy
  
end  # module AS_Extensions


# ========================
